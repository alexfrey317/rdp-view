import Foundation
import WebKit

private func statusChanged() {
    // A callback from an old session can only refresh the current session.
    Task { @MainActor in RdpBridge.current?.refresh() }
}

enum ConnectionStage: Int, CaseIterable, Identifiable {
    case unlock = 0
    case vpnSignIn = 1
    case tunnel = 2
    case workstation = 3
    case workspace = 4

    var id: Int { rawValue }

    var symbol: String {
        switch self {
        case .unlock: return "faceid"
        case .vpnSignIn: return "person.badge.key"
        case .tunnel: return "lock.shield"
        case .workstation: return "desktopcomputer"
        case .workspace: return "macwindow"
        }
    }

    func title(appName: String) -> String {
        switch self {
        case .unlock: return VpnVault.biometryLabel
        case .vpnSignIn: return "VPN Sign-In"
        case .tunnel: return "Secure Tunnel"
        case .workstation: return "Workstation"
        case .workspace: return "Opening \(appName)"
        }
    }
}

@MainActor
final class RdpBridge: ObservableObject {
    @Published var status: String = "idle"
    @Published var stage: ConnectionStage = .workstation
    @Published var stageDetail: String = ""
    @Published var usingVpn: Bool = false
    @Published var reusedVpnSession: Bool = false
    @Published var hasWarmVpnSession: Bool = false
    @Published private(set) var hasCachedVpnSession = false
    @Published var isAuthenticatingBiometrics: Bool = false
    @Published var localPort: UInt16 = 0
    @Published var reloadToken = UUID()
    @Published var activeAuthWebView: WKWebView?
    @Published var interactiveAuthWebView: WKWebView?
    @Published var mfaCode: String?
    @Published var customError: String?
    @Published private var pendingLogouts = 0
    var isSigningOutVpn: Bool { pendingLogouts > 0 }
    @Published var signOutNotice: String?

    fileprivate static weak var current: RdpBridge?
    private var prepared: WKWebView?
    private var started = 0.0
    private var authTask: Task<Void, Never>?
    private var activeAuthController: VpnAuthController?
    private var connectAttemptId: UInt64 = 0
    private var activeVpnGateway: String?
    private var activeVpnCookie: String?

    private struct VpnLogoutResult: Decodable {
        let ok: Bool
        let error: String?
    }

    private struct PendingConnect {
        let host: String
        let port: UInt16
        let domain: String
        let username: String
        let password: String
        let vpn: VpnSettings
        var ephemeralApproval: VpnLoginApproval?
        let persistVpnSession: Bool
    }

    private var pending: PendingConnect?
    private var persistVpnSession = false
    private var usedCachedCookie = false
    private var retriedExpiredCookie = false

    func takeWebView() -> WKWebView {
        defer { prepared = nil }
        return prepared ?? Self.makeWebView()
    }

    private static func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        return WKWebView(frame: .zero, configuration: config)
    }

    func record(_ stage: String) {
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        print("RDPView \(stage) +\(elapsed) ms")
    }

    func refreshVpnSession(for vpn: VpnSettings) {
        hasWarmVpnSession = vpn.enabled
            && VpnCookieCache.hasWarmSession(forGateway: vpn.normalizedGateway, username: vpn.username)
        // Reuse expires before the gateway session necessarily does.
        hasCachedVpnSession = hasWarmVpnSession || VpnCookieCache.loadAnyForLogout() != nil
    }

    private func discardCachedVpnSession() {
        VpnCookieCache.clear()
        hasWarmVpnSession = false
        hasCachedVpnSession = false
    }

    func clearVpnSession() {
        let cached = VpnCookieCache.loadAnyForLogout()
        discardCachedVpnSession()
        if let cached {
            confirmVpnLogout(sessionId: 0, gateway: cached.gatewayURL, cookie: cached.cookie)
        }
    }

    var activeStages: [ConnectionStage] {
        usingVpn ? ConnectionStage.allCases : [.workstation, .workspace]
    }

    var isBusy: Bool {
        retryID != nil || (!["idle", "disconnected"].contains(status) && !status.hasPrefix("error"))
    }

    var canRevealAuthPage: Bool {
        usingVpn && stage == .vpnSignIn && activeAuthController?.currentWebView() != nil
    }

    var connectionError: String {
        if let customError, !customError.isEmpty { return customError }
        let lower = status.lowercased()
        if lower.hasPrefix("error: loopback bind") {
            return "Another app on this iPhone is using Mosaic’s port."
        }
        if lower.hasPrefix("error: vpn auth expired") {
            return "VPN session expired. Tap Connect to sign in again."
        }
        if lower.contains("dns") || lower.contains("resolve") {
            return "Couldn’t resolve the workstation hostname through the VPN."
        }
        if lower.contains("refused") || lower.contains("timed out connecting to") && !lower.contains("vpn") {
            return "Couldn’t reach the workstation on port 3389. Check that it is awake."
        }
        if lower.hasPrefix("error: ") && (lower.contains("vpn") || lower.contains("cstp") || lower.contains("tls handshake")) {
            let detail = String(status.dropFirst("error: ".count))
            let trimmed = detail.hasSuffix(".") ? detail : "\(detail)."
            return trimmed.prefix(1).uppercased() + trimmed.dropFirst()
        }
        if Self.isChannelFailure(lower) {
            return "Windows accepted the sign-in, but the workspace connection dropped. Tap Connect to try again."
        }
        return "Connection failed. Check your VPN, workstation and sign-in."
    }

    // A nonzero port means we have already reached an authenticated workspace.
    // Both loopback origins stay reserved while the transport reconnects.
    var hasWorkspace: Bool { localPort != 0 }

    private var resumeAllowed = false
    private var retries = 0
    private var readySince: TimeInterval?
    private static let retryMilliseconds = [0, 500, 1000, 2000, 4000, 8000, 12000]

    var retryID: UInt64? {
        // Fresh SSO clears the previous page. The active RDP loop can fail
        // before Swift observes ready, even though Windows accepted the login.
        guard resumeAllowed, retries < Self.retryMilliseconds.count,
              Self.isChannelFailure(status) || (hasWorkspace && Self.isTransportLoss(status)) else { return nil }
        return connectAttemptId
    }

    var retryDelay: UInt64 {
        guard retryID != nil else { return 0 }
        return UInt64(Self.retryMilliseconds[retries]) * 1_000_000
    }

    // These are emitted only after connect_finalize. Explicit termination
    // and authentication errors must still stop the retry loop.
    private static func isChannelFailure(_ status: String) -> Bool {
        ["error: read_pdu:", "error: active_stage process:", "error: tls write response:",
         "error: tls write:", "error: loopback reconnect failed",
         "error: windows bridge timeout"].contains(where: status.hasPrefix)
    }

    private static func isTransportLoss(_ status: String) -> Bool {
        if status == "disconnected" { return true }
        guard status.hasPrefix("error: ") else { return false }
        let reason = status.dropFirst(7).lowercased()
        return ["tls write", "tcp connect:", "vpn gateway tcp connect failed:",
                "vpn transport:", "vpn server unavailable:", "timed out connecting",
                "dns timeout", "virtual tcp connect failed:",
                "tcp connection", "vpn tcp connection", "cstp connection closed",
                "tls handshake timed out"].contains(where: reason.hasPrefix)
    }

    private func updateRecovery(_ next: String, now: TimeInterval) {
        let failed = next.hasPrefix("error")
        if next == "ready" {
            readySince = now
        } else {
            // A channel that opens and immediately closes must still
            // exhaust the backoff budget.
            if let readySince, now - readySince >= 5 {
                retries = 0
            }
            readySince = nil
            if (failed || next == "disconnected") && retryID == nil {
                localPort = 0
            }
        }
    }

    func revealInteractiveAuth() {
        if let webView = activeAuthController?.currentWebView() {
            activeAuthController?.enterInteractiveMode()
            interactiveAuthWebView = webView
        }
    }

    func connect(
        host: String,
        port: UInt16,
        domain: String,
        username: String,
        password: String,
        vpn: VpnSettings = VpnSettings(),
        ephemeralApproval: VpnLoginApproval? = nil,
        persistVpnSession: Bool = true
    ) {
        let resuming = retryID != nil
        readySince = nil
        if resuming {
            retries += 1
        } else {
            retries = 0
            localPort = 0
        }
        resumeAllowed = persistVpnSession
        // A failed workstation connection can still own a non-reusable VPN session.
        if activeVpnCookie != nil && !self.persistVpnSession {
            disconnect()
        }
        connectAttemptId &+= 1
        let attemptId = connectAttemptId
        cancelInFlightAuth()
        customError = nil
        activeVpnGateway = nil
        activeVpnCookie = nil
        mfaCode = nil
        isAuthenticatingBiometrics = false
        started = ProcessInfo.processInfo.systemUptime
        Self.current = self
        usingVpn = vpn.enabled
        self.persistVpnSession = vpn.enabled && persistVpnSession
        reusedVpnSession = false
        usedCachedCookie = false
        retriedExpiredCookie = false

        let attempt = PendingConnect(
            host: host,
            port: port,
            domain: domain,
            username: username,
            password: password,
            vpn: vpn,
            ephemeralApproval: ephemeralApproval,
            persistVpnSession: vpn.enabled && persistVpnSession
        )
        pending = attempt

        guard vpn.enabled else {
            hasWarmVpnSession = false
            stage = .workstation
            stageDetail = "Connecting to \(host)…"
            startDirectRdp(attempt)
            return
        }

        let gateway = vpn.normalizedGateway
        if attempt.persistVpnSession,
           let cached = VpnCookieCache.load(forGateway: gateway, username: vpn.username) {
            hasWarmVpnSession = true
            reuseVpnSession(cached, for: attempt)
            return
        }

        hasWarmVpnSession = false
        startVpnAuthentication(attempt, configuredGateway: gateway, attemptId: attemptId)
    }

    func disconnect(signOutVpn: Bool = false) {
        connectAttemptId &+= 1
        cancelInFlightAuth()
        Self.current = nil
        prepared = nil
        pending = nil
        customError = nil
        mfaCode = nil
        isAuthenticatingBiometrics = false

        let cached = signOutVpn ? VpnCookieCache.loadAnyForLogout() : nil
        let logoutGateway = activeVpnGateway ?? cached?.gatewayURL
        let logoutCookie = activeVpnCookie ?? cached?.cookie
        activeVpnGateway = nil
        activeVpnCookie = nil

        if signOutVpn || !persistVpnSession {
            if signOutVpn {
                discardCachedVpnSession()
            }
            let hasCookieToRevoke = logoutGateway != nil && logoutCookie != nil
            if usingVpn || hasCookieToRevoke {
                let stoppedId = rdpview_stop_for_logout()
                if stoppedId != 0 || hasCookieToRevoke {
                    confirmVpnLogout(
                        sessionId: stoppedId,
                        gateway: logoutGateway ?? "",
                        cookie: logoutCookie ?? ""
                    )
                }
            } else {
                rdpview_stop()
            }
        } else if usingVpn {
            // Preserve the VPN gateway session on ordinary disconnect so quick reconnects skip SSO.
            rdpview_stop_keep_vpn()
        } else {
            rdpview_stop()
        }
        status = "idle"
        stageDetail = ""
        localPort = 0
    }

    private func confirmVpnLogout(sessionId: UInt64, gateway: String, cookie: String) {
        pendingLogouts += 1

        Task { [weak self] in
            let result: Result<Void, Error> = await Task.detached(priority: .utility) {
                let rawPtr: UnsafeMutablePointer<CChar>? = gateway.withCString { gwC in
                    cookie.withCString { ckC in
                        rdpview_vpn_confirm_logout(sessionId, gwC, ckC)
                    }
                }
                guard let rawPtr else {
                    return .failure(VpnAuthError.failed("Empty logout response."))
                }
                defer { rdpview_free_string(rawPtr) }
                let json = String(cString: rawPtr)
                guard let decoded = try? JSONDecoder().decode(VpnLogoutResult.self, from: Data(json.utf8)) else {
                    return .failure(VpnAuthError.failed("Unreadable logout response."))
                }
                if decoded.ok {
                    return .success(())
                }
                return .failure(VpnAuthError.failed(decoded.error ?? "Gateway did not confirm sign-out."))
            }.value

            guard let self else { return }
            self.pendingLogouts -= 1
            if case .failure = result {
                self.signOutNotice = "The VPN gateway didn’t confirm sign-out. Your previous session may still be active."
            }
        }
    }

    // MARK: - Connection Paths

    private func startDirectRdp(_ attempt: PendingConnect) {
        status = "connecting"
        let rc = attempt.host.withCString { h in
            attempt.username.withCString { u in
                attempt.password.withCString { p in
                    attempt.domain.withCString { d in
                        rdpview_start(h, attempt.port, u, p, d, statusChanged)
                    }
                }
            }
        }
        if rc != 0 {
            fail("Invalid workstation host or username.")
            return
        }
        // Navigation waits for the authenticated channel. Only WebKit starts early.
        if !hasWorkspace { prepared = Self.makeWebView() }
    }

    private func reuseVpnSession(_ cached: VpnCookieCache.CachedSession, for attempt: PendingConnect) {
        hasCachedVpnSession = true
        reusedVpnSession = true
        usedCachedCookie = true
        record("reusing cached vpn cookie")
        startVpnRdp(attempt, gateway: cached.gatewayURL, cookie: cached.cookie)
    }

    private func startVpnRdp(_ attempt: PendingConnect, gateway: String, cookie: String) {
        status = "connecting vpn"
        stage = .tunnel
        stageDetail = reusedVpnSession ? "Opening tunnel with active session…" : "Opening secure tunnel…"
        activeVpnGateway = gateway
        activeVpnCookie = cookie
        let rc = attempt.host.withCString { h in
            attempt.username.withCString { u in
                attempt.password.withCString { p in
                    attempt.domain.withCString { d in
                        gateway.withCString { gw in
                            cookie.withCString { ck in
                                rdpview_start_with_vpn(h, attempt.port, u, p, d, gw, ck, statusChanged)
                            }
                        }
                    }
                }
            }
        }
        if rc != 0 {
            activeVpnGateway = nil
            activeVpnCookie = nil
            if !persistVpnSession {
                confirmVpnLogout(sessionId: 0, gateway: gateway, cookie: cookie)
            }
            fail("Invalid VPN or workstation configuration.")
            return
        }
        if !hasWorkspace { prepared = Self.makeWebView() }
    }

    private func startVpnAuthentication(_ attempt: PendingConnect, configuredGateway: String, attemptId: UInt64) {
        // A fresh SSO login can select a different identity. Drop the old page first.
        localPort = 0
        status = "authenticating vpn"
        reusedVpnSession = false
        usedCachedCookie = false

        authTask = Task { [weak self] in
            guard let self, self.connectAttemptId == attemptId, !Task.isCancelled else { return }
            let vpnUser = attempt.vpn.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let unlock = attempt.ephemeralApproval == nil && !vpnUser.isEmpty && VpnVault.hasCredentials
            let controller = VpnAuthController(
                gatewayURL: configuredGateway,
                username: vpnUser,
                onStatus: { [weak self] msg in
                    guard let self, self.connectAttemptId == attemptId, self.stageDetail != msg else { return }
                    self.record("vpn \(msg)")
                    self.stageDetail = msg
                },
                onMfaCode: { [weak self] code in
                    guard let self, self.connectAttemptId == attemptId else { return }
                    self.mfaCode = code
                },
                onWebViewCreated: { [weak self] webView in
                    guard let self, self.connectAttemptId == attemptId else { return }
                    self.record("vpn sign-in page requested")
                    self.activeAuthWebView = webView
                },
                onRequireInteractive: { [weak self] webView in
                    guard let self, self.connectAttemptId == attemptId else { return }
                    self.interactiveAuthWebView = webView
                }
            )
            self.activeAuthController = controller
            // Only a matching, unexpired session is worth delaying the page for.
            let locked = unlock && attempt.persistVpnSession && !self.retriedExpiredCookie
                ? VpnCookieCache.load(forGateway: configuredGateway, username: vpnUser, includeLocked: true) : nil
            let page = unlock && locked == nil ? Task { try await controller.prepare() } : nil
            defer {
                page?.cancel()
                controller.cancel()
            }
            do {
                var approval = attempt.ephemeralApproval
                if unlock {
                    guard self.connectAttemptId == attemptId else { return }
                    self.stage = .unlock
                    self.stageDetail = "Waiting for \(VpnVault.biometryLabel)…"
                    self.isAuthenticatingBiometrics = true
                    defer {
                        if self.connectAttemptId == attemptId {
                            self.isAuthenticatingBiometrics = false
                        }
                    }
                    approval = try await VpnVault.approve(account: vpnUser)
                    guard self.connectAttemptId == attemptId, !Task.isCancelled else { return }
                    self.record("biometry approved")
                    if let locked, locked == VpnCookieCache.load(forGateway: configuredGateway, username: vpnUser, includeLocked: true) {
                        // Keep this approval for a single SSO fallback if the gateway rejects reuse.
                        self.pending?.ephemeralApproval = approval
                        self.activeAuthController = nil
                        self.authTask = nil
                        self.reuseVpnSession(locked, for: attempt)
                        return
                    }
                }

                try Task.checkCancellation()
                guard self.connectAttemptId == attemptId else { return }
                self.stage = .vpnSignIn
                self.stageDetail = "Contacting \(attempt.vpn.displayHost)…"

                if let page {
                    try await page.value
                } else {
                    try await controller.prepare()
                }
                let session = try await controller.authenticate(approval: approval)
                // The native exchange can finish after Cancel. It has issued a real session.
                guard self.connectAttemptId == attemptId, !Task.isCancelled else {
                    self.confirmVpnLogout(sessionId: 0, gateway: session.gatewayURL, cookie: session.cookie)
                    return
                }
                self.activeAuthController = nil
                self.activeAuthWebView = nil
                self.interactiveAuthWebView = nil
                self.mfaCode = nil
                self.authTask = nil

                // An older session can outlive the local reuse window. Retire it before
                // replacing its only stored handle, including when switching to manual SSO.
                if let old = VpnCookieCache.loadAnyForLogout() {
                    self.discardCachedVpnSession()
                    if old.cookie != session.cookie {
                        self.confirmVpnLogout(sessionId: 0, gateway: old.gatewayURL, cookie: old.cookie)
                    }
                }
                // Only cache VPN sessions whose identity was verified by automated sign-in,
                // so a manual sign-in as a different user cannot poison the configured account's cache.
                let cacheThisSession = attempt.persistVpnSession && !session.usedInteractiveLogin
                self.persistVpnSession = cacheThisSession
                if cacheThisSession {
                    VpnCookieCache.save(
                        forGateway: configuredGateway,
                        username: vpnUser,
                        resolvedGateway: session.gatewayURL,
                        cookie: session.cookie
                    )
                    self.refreshVpnSession(for: attempt.vpn)
                    self.persistVpnSession = self.hasWarmVpnSession
                } else {
                    self.hasWarmVpnSession = false
                }
                self.record("vpn cookie acquired")
                self.startVpnRdp(attempt, gateway: session.gatewayURL, cookie: session.cookie)
            } catch is CancellationError {
                self.resetAfterCancel(for: attemptId)
            } catch let err as VpnVaultError where isCancel(err) {
                self.resetAfterCancel(for: attemptId)
            } catch let err as VpnAuthError where isCancel(err) {
                self.resetAfterCancel(for: attemptId)
            } catch {
                self.fail(error.localizedDescription, for: attemptId)
            }
        }
    }

    private func isCancel(_ err: VpnVaultError) -> Bool {
        if case .cancelled = err { return true }
        return false
    }

    private func isCancel(_ err: VpnAuthError) -> Bool {
        if case .cancelled = err { return true }
        return false
    }

    private func resetAfterCancel(for attemptId: UInt64) {
        guard connectAttemptId == attemptId else { return }
        authTask = nil
        activeAuthController = nil
        activeAuthWebView = nil
        interactiveAuthWebView = nil
        mfaCode = nil
        isAuthenticatingBiometrics = false
        pending = nil
        if status == "authenticating vpn" {
            status = "idle"
            stageDetail = ""
        }
    }

    private func fail(_ message: String, for attemptId: UInt64? = nil) {
        if let attemptId, connectAttemptId != attemptId { return }
        authTask = nil
        activeAuthController = nil
        activeAuthWebView = nil
        interactiveAuthWebView = nil
        mfaCode = nil
        isAuthenticatingBiometrics = false
        prepared = nil
        pending = nil
        localPort = 0
        customError = message
        status = "error: \(message)"
        record("failed")
    }

    private func cancelInFlightAuth() {
        activeAuthController?.cancel()
        activeAuthController = nil
        authTask?.cancel()
        authTask = nil
        activeAuthWebView = nil
        interactiveAuthWebView = nil
    }

    fileprivate func refresh() {
        // Ignore queued Rust callbacks from a previous session while SSO auth owns the UI.
        guard authTask == nil && status != "authenticating vpn" else { return }
        guard let raw = rdpview_status() else { return }
        defer { rdpview_free_string(raw) }
        let next = String(cString: raw)

        // If a cached VPN cookie was rejected by the gateway (401/403), transparently
        // clear it and run SSO once, keeping this attempt's approval if it has one.
        if next == "error: vpn auth expired",
           usedCachedCookie,
           !retriedExpiredCookie,
           let attempt = pending {
            retriedExpiredCookie = true
            activeVpnGateway = nil
            activeVpnCookie = nil
            rdpview_stop_keep_vpn()
            discardCachedVpnSession()
            prepared = nil
            record("cached vpn cookie expired, re-authenticating")
            startVpnAuthentication(
                attempt,
                configuredGateway: attempt.vpn.normalizedGateway,
                attemptId: connectAttemptId
            )
            return
        }

        if usedCachedCookie && next != "connecting" && next != "connecting vpn" {
            pending?.ephemeralApproval?.invalidate()
            pending?.ephemeralApproval = nil
        }
        if status != next {
            let failed = next.hasPrefix("error")
            if next == "error: vpn auth expired" {
                activeVpnGateway = nil
                activeVpnCookie = nil
                discardCachedVpnSession()
            }
            if failed || next == "disconnected" {
                prepared = nil
                pending = nil
            }
            if next == "ready" {
                pending = nil
            }
            record(failed ? "failed" : next)
            status = next
            updateRecovery(next, now: ProcessInfo.processInfo.systemUptime)
            if retryID != nil { stageDetail = "Reconnecting to the workspace…" }
            applyStage(for: next)
        }
        if status == "ready" && localPort == 0 {
            localPort = rdpview_local_port()
        }
    }

    private func applyStage(for next: String) {
        switch next {
        case "connecting vpn":
            stage = .tunnel
            stageDetail = reusedVpnSession ? "Opening tunnel with active session…" : "Establishing secure tunnel…"
        case "resolving workstation":
            stage = .tunnel
            stageDetail = "Resolving workstation via VPN DNS…"
        case "connecting", "connecting tcp":
            stage = .workstation
            stageDetail = "Opening RDP connection…"
        case "rdp handshake":
            stage = .workstation
            stageDetail = "Authenticating with workstation…"
        case "waiting for windows bridge":
            stage = .workspace
            stageDetail = "Starting remote workspace…"
        case "ready":
            stage = .workspace
            stageDetail = "Connected"
        default:
            break
        }
    }
}
