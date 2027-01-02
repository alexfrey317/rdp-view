import Foundation
import WebKit

struct VpnGatewayCookie: Codable {
    let host: String
    let name: String
    let value: String
}

struct VpnSsoChallenge: Decodable {
    let ok: Bool
    let error: String?
    let gateway_url: String?
    let action_path: String?
    let opaque_xml: String?
    let login_url: String?
    let login_final_url: String?
    let token_cookie_name: String?
    let error_cookie_name: String?
    let sso_input_name: String?
    let group_select: String?
    let cookies: [VpnGatewayCookie]?
}

struct VpnSsoFinishResult: Decodable {
    let ok: Bool
    let error: String?
    let cookie: String?
    let gateway_url: String?
}

struct VpnAuthSession: Equatable {
    let cookie: String
    let gatewayURL: String
    let usedInteractiveLogin: Bool
}

enum VpnAuthError: LocalizedError {
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "VPN sign-in cancelled."
        case .failed(let msg): return msg
        }
    }
}

/// Drives OpenConnect aggregate-auth v2 SSO using an ephemeral WKWebView with
/// Microsoft Entra ID JS auto-fill and automatic fallback to an interactive sheet.
@MainActor
final class VpnAuthController: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private let gatewayURL: String
    private let username: String
    private var approval: VpnLoginApproval?
    private let onStatus: (String) -> Void
    private let onMfaCode: (String?) -> Void
    private let onWebViewCreated: (WKWebView) -> Void
    private let onRequireInteractive: (WKWebView) -> Void

    private var webView: WKWebView?
    private var challenge: VpnSsoChallenge?
    private var allowedCookieHosts: Set<String> = []
    private var continuation: CheckedContinuation<String, Error>?
    private var earlyResult: Result<String, Error>?
    private var pollTimer: Timer?
    private var fallbackTimer: Timer?
    private var cancelled = false
    private var isInteractive = false

    // Auto-fill state flags prevent retry loops on rejected credentials.
    private var filledEmail = false
    private var filledPassword = false
    private var filledTotp = false
    private var clickedSwitch = false
    private var clickedPhoneAppOtp = false
    private var clickedKmsi = false
    private var waitingFreshTotpWindow = false
    private var jsBusy = false

    init(
        gatewayURL: String,
        username: String,
        onStatus: @escaping (String) -> Void,
        onMfaCode: @escaping (String?) -> Void,
        onWebViewCreated: @escaping (WKWebView) -> Void,
        onRequireInteractive: @escaping (WKWebView) -> Void
    ) {
        self.gatewayURL = gatewayURL
        self.username = username
        self.onStatus = onStatus
        self.onMfaCode = onMfaCode
        self.onWebViewCreated = onWebViewCreated
        self.onRequireInteractive = onRequireInteractive
    }

    // Load the public page during Face ID. Only authenticate() can start filling it.
    func prepare() async throws {
        let challenge = try await Self.beginSso(gatewayURL: gatewayURL)
        try Task.checkCancellation()
        guard !cancelled else { throw VpnAuthError.cancelled }
        guard let loginURLString = challenge.login_url,
              let loginURL = URL(string: loginURLString),
              loginURL.scheme?.lowercased() == "https",
              let gwURLString = challenge.gateway_url,
              let gwHost = URL(string: gwURLString)?.host?.lowercased() else {
            throw VpnAuthError.failed("Invalid SSO challenge returned by VPN gateway.")
        }
        self.challenge = challenge
        // Capture SSO token/error cookies strictly from the resolved VPN gateway host.
        self.allowedCookieHosts = [gwHost]

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 740), configuration: config)
        view.navigationDelegate = self
        webView = view
        onWebViewCreated(view)
        view.load(URLRequest(url: loginURL))
    }

    func authenticate(approval: VpnLoginApproval?) async throws -> VpnAuthSession {
        try Task.checkCancellation()
        guard !cancelled, let challenge else { throw VpnAuthError.cancelled }
        self.approval = approval
        onStatus(approval != nil ? "Signing in automatically…" : "Waiting for VPN sign-in…")
        let ssoToken = try await runWebAuth()
        try Task.checkCancellation()

        onStatus("Finalizing VPN session…")
        onMfaCode(nil)
        let interactive = isInteractive || approval == nil
        return try await Self.finishSso(
            challenge: challenge,
            ssoToken: ssoToken,
            usedInteractiveLogin: interactive
        )
    }

    func cancel() {
        cancelled = true
        finishWebAuth(with: .failure(VpnAuthError.cancelled))
    }

    /// Hands control over to the interactive SAML sheet, clears unlocked secrets, and halts
    /// JS auto-fill so it cannot fight user input or abort the sheet on a mistyped password/code.
    func enterInteractiveMode() {
        isInteractive = true
        stopAutoFill()
        onMfaCode(nil)
    }

    private func stopAutoFill() {
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        guard let approval else { return }
        approval.invalidate()
        self.approval = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "formChanged", contentWorld: .defaultClient)
        // stopLoading() leaves page timers running.
        webView?.evaluateJavaScript("""
            window.__rdpviewForms?.disconnect();
            clearTimeout(window.__rdpviewFillTimer);
            """, in: nil, in: .defaultClient) { _ in }
    }

    func currentWebView() -> WKWebView? { continuation == nil ? nil : webView }

    // MARK: - Rust FFI SSO Calls

    private static func beginSso(gatewayURL: String) async throws -> VpnSsoChallenge {
        try Task.checkCancellation()
        return try await Task.detached(priority: .userInitiated) {
            let rawPtr = gatewayURL.withCString { rdpview_vpn_sso_begin($0) }
            guard let rawPtr else { throw VpnAuthError.failed("Empty response from VPN init.") }
            defer { rdpview_free_string(rawPtr) }
            let json = String(cString: rawPtr)
            let decoded = try JSONDecoder().decode(VpnSsoChallenge.self, from: Data(json.utf8))
            guard decoded.ok else {
                throw VpnAuthError.failed(decoded.error ?? "VPN gateway init failed.")
            }
            return decoded
        }.value
    }

    private static func finishSso(
        challenge: VpnSsoChallenge,
        ssoToken: String,
        usedInteractiveLogin: Bool
    ) async throws -> VpnAuthSession {
        let gw = challenge.gateway_url ?? ""
        let action = challenge.action_path ?? "/"
        let opaque = challenge.opaque_xml ?? ""
        let inputName = challenge.sso_input_name ?? "sso-token"
        let group = challenge.group_select ?? ""
        let cookiesJSON: String
        if let cookies = challenge.cookies, !cookies.isEmpty,
           let encoded = try? JSONEncoder().encode(cookies),
           let str = String(data: encoded, encoding: .utf8) {
            cookiesJSON = str
        } else {
            cookiesJSON = ""
        }
        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let rawPtr: UnsafeMutablePointer<CChar>? = gw.withCString { gwC in
                action.withCString { actC in
                    opaque.withCString { opC in
                        inputName.withCString { inC in
                            ssoToken.withCString { tokC in
                                group.withCString { grpC in
                                    cookiesJSON.withCString { ckC in
                                        rdpview_vpn_sso_finish(gwC, actC, opC, inC, tokC, grpC, ckC)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            guard let rawPtr else { throw VpnAuthError.failed("Empty response finalizing VPN session.") }
            defer { rdpview_free_string(rawPtr) }
            try Task.checkCancellation()
            let json = String(cString: rawPtr)
            let decoded = try JSONDecoder().decode(VpnSsoFinishResult.self, from: Data(json.utf8))
            guard decoded.ok, let cookie = decoded.cookie, !cookie.isEmpty else {
                throw VpnAuthError.failed(decoded.error ?? "VPN session exchange failed.")
            }
            let resolvedGateway = (decoded.gateway_url?.isEmpty == false) ? decoded.gateway_url! : gw
            return VpnAuthSession(
                cookie: cookie,
                gatewayURL: resolvedGateway,
                usedInteractiveLogin: usedInteractiveLogin
            )
        }.value
    }

    // MARK: - Ephemeral WKWebView Lifecycle

    private func runWebAuth() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if let earlyResult {
                    cont.resume(with: earlyResult)
                    return
                }
                guard !cancelled, let view = webView else {
                    cont.resume(throwing: VpnAuthError.cancelled)
                    return
                }
                self.continuation = cont

                // If user has no saved VPN password in vault, show the SAML page right away.
                if approval == nil {
                    handOffToInteractive(view)
                } else {
                    view.configuration.userContentController.add(self, contentWorld: .defaultClient, name: "formChanged")
                    // If auto-fill hasn't finished within 14s, present the live sheet so user can intervene.
                    fallbackTimer = Timer.scheduledTimer(withTimeInterval: 14.0, repeats: false) { [weak self] _ in
                        Task { @MainActor in
                            guard let self, let view = self.webView, self.continuation != nil else { return }
                            self.onStatus("Finish sign-in in the window")
                            self.handOffToInteractive(view)
                        }
                    }
                }

                // Keep a fallback for cookie changes, CSS transitions and the next TOTP window.
                let fastUntil = ProcessInfo.processInfo.systemUptime + 14
                pollTimer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: true) { [weak self] timer in
                    if ProcessInfo.processInfo.systemUptime >= fastUntil {
                        timer.fireDate = Date(timeIntervalSinceNow: 0.45)
                    }
                    Task { @MainActor in
                        self?.tick()
                    }
                }

                tick()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    private func finishWebAuth(with result: Result<String, Error>) {
        pollTimer?.invalidate()
        pollTimer = nil
        stopAutoFill()

        if let view = webView {
            view.navigationDelegate = nil
            view.stopLoading()
        }
        webView = nil

        guard let cont = continuation else {
            // A navigation can finish before Face ID. Never cache an unverified identity.
            if !cancelled {
                earlyResult = result
                isInteractive = true
            }
            return
        }
        continuation = nil
        cont.resume(with: result)
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "https" || scheme == "about" {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if let http = navigationResponse.response as? HTTPURLResponse,
           let url = http.url,
           let host = url.host?.lowercased(),
           allowedCookieHosts.contains(host) {
            let tokenName = challenge?.token_cookie_name ?? "acSamlv2Token"
            let errorName = challenge?.error_cookie_name ?? "acSamlv2Error"
            let headers = http.allHeaderFields.reduce(into: [String: String]()) { acc, pair in
                if let k = pair.key as? String, let v = pair.value as? String { acc[k] = v }
            }
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url) {
                let cookieHost = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                guard cookieHost == host else { continue }
                if cookie.name == tokenName && !cookie.value.isEmpty {
                    decisionHandler(.allow)
                    finishWebAuth(with: .success(cookie.value))
                    return
                }
                if cookie.name == errorName && !cookie.value.isEmpty {
                    decisionHandler(.allow)
                    finishWebAuth(with: .failure(VpnAuthError.failed("VPN SSO error: \(cookie.value)")))
                    return
                }
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        tick()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        finishWebAuth(with: .failure(VpnAuthError.failed("VPN sign-in page failed to load: \(error.localizedDescription)")))
    }

    private func handOffToInteractive(_ view: WKWebView) {
        guard !isInteractive else { return }
        enterInteractiveMode()
        onRequireInteractive(view)
    }

    // MARK: - Cookie Polling & Entra ID Auto-Fill

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard continuation != nil, !isInteractive, let view = webView,
              message.webView === view, message.frameInfo.isMainFrame else { return }
        runEntraAutoFill(in: view)
    }

    private func tick() {
        guard continuation != nil, let view = webView else { return }
        checkGatewayCookies(in: view)
        if approval != nil && !isInteractive {
            runEntraAutoFill(in: view)
        }
    }

    private func checkGatewayCookies(in view: WKWebView) {
        guard let challenge else { return }
        let tokenName = challenge.token_cookie_name ?? "acSamlv2Token"
        let errorName = challenge.error_cookie_name ?? "acSamlv2Error"

        view.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            Task { @MainActor in
                guard let self, self.continuation != nil else { return }
                for cookie in cookies {
                    // Require an exact gateway host match so sibling subdomains cannot forge
                    // parent-domain token or error cookies.
                    let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                    guard self.allowedCookieHosts.contains(domain) else { continue }
                    if cookie.name == tokenName && !cookie.value.isEmpty {
                        self.finishWebAuth(with: .success(cookie.value))
                        return
                    }
                    if cookie.name == errorName && !cookie.value.isEmpty {
                        self.finishWebAuth(with: .failure(VpnAuthError.failed("VPN SSO error: \(cookie.value)")))
                        return
                    }
                }
            }
        }
    }

    private func runEntraAutoFill(in view: WKWebView) {
        guard !jsBusy,
              let url = view.url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "login.microsoftonline.com" else {
            return
        }
        jsBusy = true

        let inspectJS = """
        (function() {
            // Entra replaces forms in place. Send only a wake-up, never page contents.
            if (!window.__rdpviewForms) {
                var pending = false;
                window.__rdpviewForms = new MutationObserver(function() {
                    if (pending) return;
                    pending = true;
                    requestAnimationFrame(function() {
                        pending = false;
                        window.webkit?.messageHandlers?.formChanged?.postMessage(null);
                    });
                });
                window.__rdpviewForms.observe(document, {
                    childList: true, subtree: true, attributes: true,
                    attributeFilter: ['class', 'style', 'hidden', 'readonly', 'disabled']
                });
            }
            function vis(el) {
                if (!el) return false;
                var s = window.getComputedStyle(el);
                if (s.display === 'none' || s.visibility === 'hidden' || s.opacity === '0') return false;
                var r = el.getBoundingClientRect();
                return r.width > 0 && r.height > 0;
            }
            function txt(sel) {
                var el = document.querySelector(sel);
                return (el && vis(el)) ? (el.innerText || el.textContent || '').trim() : '';
            }
            var emailEl = document.querySelector('input[name="loginfmt"]');
            var passEl = document.querySelector('input[type="password"][name="passwd"]');
            var otpEl = document.querySelector('#idTxtBx_SAOTCC_OTC, input[name="otc"]');
            var proofOtp = document.querySelector('#idDiv_SAOTCS_Proofs [data-value="PhoneAppOTP"]');
            var switchEl = document.querySelector('#signInAnotherWay, #idA_SAOTCAS_Trouble, #idA_SAOTCS_Lost');
            var kmsiEl = document.querySelector('#KmsiDescription');
            var kmsiNo = document.querySelector('#idBtn_Back');
            var pushNum = txt('#idRichContext_DisplaySign');
            var errMsg = txt('#passwordError') || txt('#usernameError') || txt('#idSpan_SAOTCC_Error_OTC');
            var displayName = txt('#displayName');
            var passFormOk = !!(passEl && passEl.form && (passEl.form.method || '').toLowerCase() === 'post');
            return {
                email: vis(emailEl) && !emailEl.readOnly,
                password: vis(passEl) && passFormOk,
                displayName: displayName,
                otp: vis(otpEl),
                proofOtp: vis(proofOtp),
                canSwitch: vis(switchEl),
                kmsi: vis(kmsiEl) && vis(kmsiNo),
                pushNum: pushNum,
                error: errMsg
            };
        })();
        """

        view.evaluateJavaScript(inspectJS, in: nil, in: .defaultClient) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.jsBusy = false
                guard self.continuation != nil,
                      !self.isInteractive,
                      case .success(let raw) = result,
                      let state = raw as? [String: Any] else { return }
                self.handleEntraState(state, in: view)
            }
        }
    }

    private func handleEntraState(_ state: [String: Any], in view: WKWebView) {
        if let err = state["error"] as? String, !err.isEmpty {
            finishWebAuth(with: .failure(VpnAuthError.failed(err)))
            return
        }

        if (state["email"] as? Bool) == true && !filledEmail {
            filledEmail = true
            onStatus("Entering VPN account…")
            fillAndClick(
                in: view,
                inputSelector: "input[name=\"loginfmt\"]",
                value: username,
                buttonSelector: "#idSIButton9"
            )
            return
        }

        if (state["password"] as? Bool) == true && !filledPassword {
            let shown = (state["displayName"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !shown.isEmpty && shown.lowercased() != username.lowercased() {
                onStatus("Confirm account in sign-in window")
                handOffToInteractive(view)
                return
            }
            guard let password = approval?.takePassword() else {
                handOffToInteractive(view)
                return
            }
            filledPassword = true
            onStatus("Verifying password…")
            fillAndClick(
                in: view,
                inputSelector: "input[type=\"password\"][name=\"passwd\"]",
                value: password,
                buttonSelector: "#idSIButton9",
                expectedDisplayName: username
            )
            return
        }

        if (state["otp"] as? Bool) == true && !filledTotp {
            onMfaCode(nil)
            guard let key = approval?.peekTotpKey() else {
                onStatus("Enter verification code")
                handOffToInteractive(view)
                return
            }
            if TOTP.secondsRemaining(for: key) <= 2 {
                if !waitingFreshTotpWindow {
                    waitingFreshTotpWindow = true
                    onStatus("Waiting for fresh authenticator code…")
                }
                return
            }
            guard let consumed = approval?.takeTotpKey() else { return }
            filledTotp = true
            waitingFreshTotpWindow = false
            onStatus("Submitting authenticator code…")
            let code = TOTP.code(for: consumed)
            fillAndClick(
                in: view,
                inputSelector: "#idTxtBx_SAOTCC_OTC, input[name=\"otc\"]",
                value: code,
                buttonSelector: "#idSubmit_SAOTCC_Continue"
            )
            return
        }

        if (state["proofOtp"] as? Bool) == true && !clickedPhoneAppOtp, approval?.hasTotp == true {
            clickedPhoneAppOtp = true
            onMfaCode(nil)
            onStatus("Selecting authenticator code…")
            clickElement(in: view, selector: "#idDiv_SAOTCS_Proofs [data-value=\"PhoneAppOTP\"]")
            return
        }

        if let pushNum = state["pushNum"] as? String, !pushNum.isEmpty {
            if approval?.hasTotp == true {
                if !clickedSwitch && (state["canSwitch"] as? Bool) == true {
                    clickedSwitch = true
                    onStatus("Switching to authenticator code…")
                    clickElement(in: view, selector: "#signInAnotherWay, #idA_SAOTCAS_Trouble, #idA_SAOTCS_Lost")
                    return
                }
                // Wait for Entra SPA transition after clicking switch; keep fallback timer armed.
                if clickedSwitch {
                    return
                }
            }
            // User is approving push MFA externally; keep the connecting screen focused.
            fallbackTimer?.invalidate()
            fallbackTimer = nil
            onMfaCode(pushNum)
            onStatus("Approve in Microsoft Authenticator")
            return
        }

        if (state["kmsi"] as? Bool) == true && !clickedKmsi {
            clickedKmsi = true
            onMfaCode(nil)
            onStatus("Completing SSO…")
            clickElement(in: view, selector: "#idBtn_Back")
            return
        }
    }

    private static let entraOrigin = "https://login.microsoftonline.com"

    private func fillAndClick(
        in view: WKWebView,
        inputSelector: String,
        value: String,
        buttonSelector: String,
        expectedDisplayName: String = ""
    ) {
        let js = """
        (function(expectedOrigin, sel, val, btnSel, expectedDisplayName) {
            if (window.location.origin !== expectedOrigin) return false;
            var el = document.querySelector(sel);
            if (!el) return false;
            if (expectedDisplayName) {
                var dn = document.querySelector('#displayName');
                var shown = dn ? (dn.innerText || dn.textContent || '').trim().toLowerCase() : '';
                if (shown && shown !== expectedDisplayName.toLowerCase()) return false;
            }
            var setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value').set;
            if (setter) { setter.call(el, val); } else { el.value = val; }
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
            if (window.__rdpviewFillTimer) { clearTimeout(window.__rdpviewFillTimer); }
            // Give the form's change handlers a turn. Wait longer only while submission is disabled.
            var attempts = 0;
            window.__rdpviewFillTimer = setTimeout(function submit() {
                window.__rdpviewFillTimer = 0;
                if (window.location.origin !== expectedOrigin || !el.isConnected || el.value !== val) return;
                var btn = document.querySelector(btnSel);
                if (btn && !btn.disabled && btn.getAttribute('aria-disabled') !== 'true') {
                    btn.click();
                } else if (++attempts < 20) {
                    window.__rdpviewFillTimer = setTimeout(submit, 30);
                }
            }, 0);
            return true;
        })(expectedOrigin, sel, val, btnSel, expectedDisplayName);
        """
        view.callAsyncJavaScript(
            js,
            arguments: [
                "expectedOrigin": Self.entraOrigin,
                "sel": inputSelector,
                "val": value,
                "btnSel": buttonSelector,
                "expectedDisplayName": expectedDisplayName,
            ],
            in: nil,
            in: .defaultClient
        ) { _ in }
    }

    private func clickElement(in view: WKWebView, selector: String) {
        let js = """
        (function(expectedOrigin, sel) {
            if (window.location.origin !== expectedOrigin) return false;
            var el = document.querySelector(sel);
            if (el) { el.click(); return true; }
            return false;
        })(expectedOrigin, sel);
        """
        view.callAsyncJavaScript(
            js,
            arguments: ["expectedOrigin": Self.entraOrigin, "sel": selector],
            in: nil,
            in: .defaultClient
        ) { _ in }
    }
}
