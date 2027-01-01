import SwiftUI

private enum WorkspaceApp: String, CaseIterable, Identifiable {
    case mosaic, progress

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .mosaic: return "square.grid.2x2"
        case .progress: return "checklist"
        }
    }
}

struct ContentView: View {
    @StateObject private var bridge = RdpBridge()
    @AppStorage("workspace") private var app: WorkspaceApp = UserDefaults.standard.object(forKey: "mobile_mosaic") as? Bool == false ? .progress : .mosaic
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var phase

    @State private var login = Login()
    @State private var vpn = VpnSettings()
    @State private var setupVpnPassword = ""
    @State private var setupTotpSecret = ""
    @State private var saved = false
    @State private var remember = true
    @State private var notice = ""
    @State private var options = false
    @State private var showSettings = false
    @State private var loaded = false
    @State private var opened = Set<WorkspaceApp>()

    var body: some View {
        Group {
            if bridge.hasWorkspace {
                workspace
                    .allowsHitTesting(bridge.status == "ready")
                    .accessibilityHidden(bridge.status != "ready")
                    .disabled(bridge.status != "ready")
                    .transition(.opacity)
                    .overlay(alignment: .top) {
                        if bridge.status != "ready" {
                            reconnectingPill
                        }
                    }
            } else {
                preWorkspace
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.88), value: bridge.hasWorkspace)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86), value: bridge.isBusy)
        .tint(.indigo)
        .safeAreaInset(edge: .top, spacing: 0) {
            if let message = bridge.signOutNotice {
                HStack {
                    Label(message, systemImage: "exclamationmark.shield.fill")
                        .font(.callout)
                    Button {
                        bridge.signOutNotice = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Dismiss sign-out notice")
                }
                .padding(.leading)
                .background(.regularMaterial)
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            vpn = LoginStore.loadVpnSettings()
            bridge.refreshVpnSession(for: vpn)
            do {
                if let stored = try LoginStore.load() {
                    login = stored
                    saved = true
                    connect()  // A home screen icon opens straight into its app.
                }
            } catch {
                notice = "Couldn’t read Keychain. Sign in again."
            }
        }
        .onOpenURL { url in
            if let next = WorkspaceApp(rawValue: url.host ?? "") { selectApp(next) }
        }
        .task(id: phase == .active ? bridge.retryID : nil) {
            guard phase == .active, saved, let id = bridge.retryID else { return }
            do {
                try await Task.sleep(nanoseconds: bridge.retryDelay)
            } catch { return }
            guard !Task.isCancelled, phase == .active, bridge.retryID == id else { return }
            connect()
        }
        .onChange(of: phase) { newPhase in
            if newPhase == .active {
                bridge.refreshVpnSession(for: vpn)
            }
        }
        .sheet(isPresented: Binding(
            get: { bridge.interactiveAuthWebView != nil },
            set: { shown in if !shown { bridge.interactiveAuthWebView = nil } }
        )) {
            if let webView = bridge.interactiveAuthWebView {
                InteractiveVpnAuthSheet(webView: webView) {
                    bridge.disconnect()
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            ConnectionSettingsSheet(
                login: $login,
                vpn: $vpn,
                hasCachedVpnSession: bridge.hasCachedVpnSession,
                onSave: saveUpdatedSettings,
                onClearVpnSession: bridge.clearVpnSession,
                onForgetAll: forgetAll
            )
        }
        .overlay {
            if shouldHideForPrivacy {
                Color(uiColor: .systemBackground).ignoresSafeArea()
            }
        }
    }

    private var shouldHideForPrivacy: Bool {
        if phase == .background { return true }
        if phase != .active && bridge.hasWorkspace { return true }
        if phase != .active && !bridge.isAuthenticatingBiometrics { return true }
        return false
    }

    private var reconnectingPill: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Reconnecting…").font(.subheadline.weight(.medium))
            Button("Cancel") { bridge.disconnect() }
                .font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        .padding(.top, 12)
    }

    private func selectApp(_ next: WorkspaceApp) {
        if bridge.hasWorkspace { opened.insert(app) }
        app = next
    }

    // MARK: - Pre-Workspace UI

    private var preWorkspace: some View {
        ZStack {
            // Keep headless SAML WKWebView attached to the foreground window while auto-filling.
            if let authWebView = bridge.activeAuthWebView, bridge.interactiveAuthWebView == nil {
                HostedWebView(webView: authWebView)
                    .frame(width: 390, height: 740)
                    .opacity(0.001)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            AmbientLaunchBackground(active: bridge.isBusy)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 22) {
                    brandHeader
                        .padding(.top, saved ? 44 : 24)

                    if bridge.isBusy {
                        connectingTimelineCard
                            .transition(.asymmetric(insertion: .opacity.combined(with: .move(edge: .bottom)),
                                                    removal: .opacity))
                    } else {
                        workspacePicker

                        if saved {
                            savedSummaryCard
                        } else {
                            firstLaunchCards
                        }

                        if !notice.isEmpty {
                            statusBanner(icon: "info.circle.fill", text: notice, tint: .secondary)
                        }

                        if bridge.isSigningOutVpn {
                            statusBanner(icon: "lock.slash.fill", text: "Signing out of VPN gateway…", tint: .indigo)
                        }

                        if bridge.status.hasPrefix("error") {
                            errorRecoveryBanner
                        }

                        connectActionButton

                        if !voiceOver {
                            Text("Tap with two fingers in the workspace to switch app, reload or disconnect.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 12)
                        }
                    }
                }
                .frame(maxWidth: 440)
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var brandHeader: some View {
        VStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.indigo, Color(red: 0.24, green: 0.36, blue: 0.86)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 68, height: 68)
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(.white.opacity(0.24), lineWidth: 1)
                    )
                    .shadow(color: Color.indigo.opacity(colorScheme == .dark ? 0.45 : 0.28), radius: 16, y: 8)
                    .overlay {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                if vpn.enabled {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(Color.teal.gradient, in: Circle())
                        .overlay(Circle().strokeBorder(Color(uiColor: .systemBackground), lineWidth: 2))
                        .offset(x: 4, y: 4)
                        .accessibilityHidden(true)
                }
            }

            VStack(spacing: 4) {
                Text("RDPView")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .tracking(-0.3)

                Text(headerSubtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var headerSubtitle: String {
        if saved && !login.host.isEmpty {
            return vpn.enabled ? "\(login.host) · Built-in VPN" : login.host
        }
        return "Remote Workstation"
    }

    private var workspacePicker: some View {
        HStack(spacing: 6) {
            ForEach(WorkspaceApp.allCases) { target in
                let selected = app == target
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.85)) {
                        selectApp(target)
                    }
                } label: {
                    Label(target.title, systemImage: target.symbol)
                        .font(.subheadline.weight(selected ? .semibold : .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            selected
                                ? Color.indigo.opacity(colorScheme == .dark ? 0.28 : 0.14)
                                : Color.clear,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .foregroundStyle(selected ? .primary : .secondary)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(cardSurface)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(cardStroke, lineWidth: 1)
        }
    }

    // MARK: - Saved Summary Card

    private var savedSummaryCard: some View {
        let accountLabel = login.domain.isEmpty ? login.username : "\(login.domain)\\\(login.username)"

        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                iconBadge("desktopcomputer", tint: .indigo)
                VStack(alignment: .leading, spacing: 2) {
                    Text(login.host)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Text(accountLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    showSettings = true
                } label: {
                    Label("Settings", systemImage: "slider.horizontal.3")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Connection settings")
            }
            .padding(16)

            Divider().padding(.leading, 60)

            HStack(spacing: 12) {
                iconBadge(vpn.enabled ? "lock.shield.fill" : "network", tint: vpn.enabled ? .teal : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(vpn.enabled ? "Built-in VPN" : "Direct Connection")
                        .font(.subheadline.weight(.medium))
                    Text(vpn.enabled ? vpn.displayHost : "Uses active network or external VPN")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if vpn.enabled {
                    vpnBadge(warmSession: bridge.hasWarmVpnSession)
                }
            }
            .padding(16)
        }
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(cardSurface)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(cardStroke, lineWidth: 1)
        }
    }

    private func vpnBadge(warmSession: Bool) -> some View {
        let label: String
        let color: Color
        if warmSession {
            label = "Session warm"
            color = .green
        } else if VpnVault.hasCredentials {
            label = VpnVault.biometryLabel
            color = .indigo
        } else {
            label = "Manual SSO"
            color = .orange
        }
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(color.opacity(0.14), in: Capsule())
        .foregroundStyle(color)
    }

    // MARK: - First-Launch Setup Cards

    private var firstLaunchCards: some View {
        VStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 14) {
                sectionTitle("Workstation", symbol: "desktopcomputer", tint: .indigo)

                formRow(symbol: "server.rack") {
                    TextField("Workstation hostname or IP", text: $login.host)
                        .textContentType(.URL)
                }
                Divider()
                formRow(symbol: "building.2") {
                    TextField("Domain (optional)", text: $login.domain)
                }
                Divider()
                formRow(symbol: "person") {
                    TextField("Username", text: $login.username)
                        .textContentType(.username)
                }
                Divider()
                formRow(symbol: "key") {
                    SecureField("Password", text: $login.password)
                        .textContentType(.password)
                }
                Divider()
                Toggle("Remember on this iPhone", isOn: $remember)
                    .font(.subheadline)
            }
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .padding(18)
            .background {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(cardSurface)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(cardStroke, lineWidth: 1)
            }

            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    sectionTitle("Built-in VPN", symbol: "lock.shield", tint: .teal)
                    Spacer()
                    Toggle(
                        "Enable built-in VPN",
                        isOn: $vpn.enabled.animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.85))
                    )
                    .labelsHidden()
                }

                if vpn.enabled {
                    Divider()
                    formRow(symbol: "globe") {
                        TextField("Gateway URL (https://vpn.example.com)", text: $vpn.gatewayURL)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                    }
                    Divider()
                    formRow(symbol: "envelope") {
                        TextField("VPN Email / Username", text: $vpn.username)
                            .keyboardType(.emailAddress)
                            .textContentType(.username)
                    }
                    Divider()
                    formRow(symbol: "faceid") {
                        SecureField("VPN Password (optional — uses \(VpnVault.biometryLabel))", text: $setupVpnPassword)
                            .textContentType(.password)
                    }
                    Divider()
                    formRow(symbol: "clock.badge.checkmark") {
                        SecureField("Authenticator TOTP secret (optional)", text: $setupTotpSecret)
                    }

                    if let totpFeedback = setupTotpFeedback {
                        Label(
                            totpFeedback.text,
                            systemImage: totpFeedback.valid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(totpFeedback.valid ? .green : .red)
                    }

                    Text("Sealed locally with \(VpnVault.biometryLabel) and the Secure Enclave. Leave VPN password blank to sign in manually in the SSO sheet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Connect over an in-app AnyConnect / OpenConnect tunnel without switching apps.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .padding(18)
            .background {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(cardSurface)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(cardStroke, lineWidth: 1)
            }
        }
    }

    private var setupTotpFeedback: (valid: Bool, text: String)? {
        let trimmed = setupTotpSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let key = TOTP.parse(trimmed) else {
            return (false, "Invalid Base32 key or otpauth://totp/ URI")
        }
        if setupVpnPassword.isEmpty {
            return (false, "Enter a VPN password above to enable authenticator auto-fill")
        }
        return (true, "Valid \(key.digits)-digit TOTP key")
    }

    // MARK: - Stepped Connection Timeline

    private var connectingTimelineCard: some View {
        let stages = bridge.activeStages

        return VStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Connecting to \(app.title)")
                            .font(.headline)
                        Text(login.host)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    ProgressView()
                }

                Divider()

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(stages.enumerated()), id: \.element.id) { idx, item in
                        timelineRow(
                            stage: item,
                            state: stepState(for: item),
                            isLast: idx == stages.count - 1
                        )
                    }
                }
            }
            .padding(20)
            .background {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(cardSurface)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(cardStroke, lineWidth: 1)
            }

            if let code = bridge.mfaCode, !code.isEmpty {
                VStack(spacing: 6) {
                    Text("Approve in Microsoft Authenticator")
                        .font(.subheadline.weight(.semibold))
                    Text(code)
                        .font(.system(size: 40, weight: .bold, design: .monospaced))
                        .foregroundStyle(.indigo)
                        .accessibilityLabel("Authenticator approval number \(code)")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .background {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(cardSurface)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.indigo.opacity(0.35), lineWidth: 1.5)
                }
            }

            if bridge.canRevealAuthPage {
                Button {
                    bridge.revealInteractiveAuth()
                } label: {
                    Label("Show Sign-In Page", systemImage: "safari")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }

            Button(role: .cancel) {
                bridge.disconnect()
            } label: {
                Text("Cancel")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .buttonBorderShape(.roundedRectangle(radius: 14))
        }
    }

    private enum StepState { case completed, active, pending }

    private func stepState(for item: ConnectionStage) -> StepState {
        if item.rawValue < bridge.stage.rawValue { return .completed }
        if item == bridge.stage { return .active }
        return .pending
    }

    private func timelineRow(stage: ConnectionStage, state: StepState, isLast: Bool) -> some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 0) {
                ZStack {
                    switch state {
                    case .completed:
                        Circle()
                            .fill(Color.green)
                            .frame(width: 24, height: 24)
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                    case .active:
                        Circle()
                            .fill(Color.indigo.opacity(0.18))
                            .frame(width: 24, height: 24)
                        Circle()
                            .fill(Color.indigo)
                            .frame(width: 10, height: 10)
                    case .pending:
                        Circle()
                            .strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1.5)
                            .frame(width: 24, height: 24)
                    }
                }
                if !isLast {
                    Rectangle()
                        .fill(state == .completed ? Color.green.opacity(0.45) : Color.secondary.opacity(0.2))
                        .frame(width: 2, height: 26)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(stage.title(appName: app.title))
                    .font(.subheadline.weight(state == .active ? .semibold : .medium))
                    .foregroundStyle(state == .pending ? .secondary : .primary)

                if state == .active && !bridge.stageDetail.isEmpty {
                    Text(bridge.stageDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if state == .completed && bridge.reusedVpnSession && (stage == .unlock || stage == .vpnSignIn) {
                    Text("Session reused")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 2)

            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Buttons & Banners

    private var canConnect: Bool {
        guard login.valid && vpn.valid else { return false }
        if !saved && vpn.enabled, let fb = setupTotpFeedback, !fb.valid { return false }
        return true
    }

    private var connectActionButton: some View {
        let usesBiometry = vpn.enabled && !bridge.hasWarmVpnSession && (saved ? VpnVault.hasCredentials : (remember && !setupVpnPassword.isEmpty))
        let label = usesBiometry ? "Connect with \(VpnVault.biometryLabel)" : "Connect to \(app.title)"
        let icon = usesBiometry ? "faceid" : "arrow.right.circle.fill"

        return Button(action: connect) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.body.weight(.semibold))
                Text(label)
                    .font(.headline)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .background(
                LinearGradient(
                    colors: canConnect
                        ? [Color.indigo, Color(red: 0.25, green: 0.37, blue: 0.87)]
                        : [Color.secondary.opacity(0.35), Color.secondary.opacity(0.35)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .shadow(color: canConnect ? Color.indigo.opacity(0.28) : .clear, radius: 12, y: 6)
        }
        .buttonStyle(.plain)
        .disabled(!canConnect)
    }

    private var errorRecoveryBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(bridge.connectionError)
                    .font(.callout)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            if saved {
                HStack(spacing: 12) {
                    Button("Edit Settings") { showSettings = true }
                        .font(.caption.weight(.semibold))
                    if bridge.hasCachedVpnSession {
                        Button("Clear VPN Session") { bridge.clearVpnSession() }
                            .font(.caption.weight(.semibold))
                    }
                }
            }
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.red.opacity(colorScheme == .dark ? 0.16 : 0.08))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.red.opacity(0.28), lineWidth: 1)
        }
    }

    private func statusBanner(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text).font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(cardSurface)
        }
    }

    // MARK: - Styling Helpers

    private var cardSurface: Color {
        colorScheme == .dark
            ? Color(red: 0.11, green: 0.12, blue: 0.17).opacity(0.92)
            : Color(uiColor: .secondarySystemGroupedBackground)
    }

    private var cardStroke: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
    }

    private func sectionTitle(_ text: String, symbol: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
        }
    }

    private func iconBadge(_ symbol: String, tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(tint)
            .frame(width: 34, height: 34)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func formRow<Content: View>(symbol: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            content()
        }
    }

    // MARK: - Actions & Lifecycle

    private func connect() {
        login.host = login.host.trimmingCharacters(in: .whitespacesAndNewlines)
        login.domain = login.domain.trimmingCharacters(in: .whitespacesAndNewlines)
        login.username = login.username.trimmingCharacters(in: .whitespacesAndNewlines)
        vpn.gatewayURL = vpn.gatewayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        vpn.username = vpn.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard login.valid && vpn.valid else { return }
        notice = ""

        var oneTimeApproval: VpnLoginApproval?
        if !saved {
            if remember {
                do {
                    if vpn.enabled && !setupVpnPassword.isEmpty {
                        try VpnVault.save(account: vpn.username, password: setupVpnPassword, totpSecret: setupTotpSecret)
                    }
                    try LoginStore.save(login)
                    try LoginStore.saveVpnSettings(vpn)
                    saved = true
                } catch {
                    notice = error.localizedDescription
                    return
                }
            } else if vpn.enabled && !setupVpnPassword.isEmpty {
                oneTimeApproval = VpnLoginApproval.ephemeral(
                    account: vpn.username,
                    password: setupVpnPassword,
                    totpSecret: setupTotpSecret
                )
            }
            setupVpnPassword = ""
            setupTotpSecret = ""
        }

        if !bridge.hasWorkspace { opened.removeAll() }
        bridge.connect(
            host: login.host,
            port: 3389,
            domain: login.domain,
            username: login.username,
            password: login.password,
            vpn: vpn,
            ephemeralApproval: oneTimeApproval,
            persistVpnSession: saved
        )
        if !saved { login.password = "" }
    }

    private func saveUpdatedSettings(
        _ newLogin: Login,
        _ newVpn: VpnSettings,
        _ newVpnPassword: String,
        _ newTotpSecret: String,
        _ removeTotp: Bool
    ) async throws {
        let usernameChanged = newVpn.username.lowercased() != vpn.username.lowercased()
        let gatewayChanged = newVpn.canonicalGateway != vpn.canonicalGateway
            || usernameChanged
            || !newVpn.enabled
        let cleanTotp = newTotpSecret.trimmingCharacters(in: .whitespacesAndNewlines)

        if newVpn.enabled {
            if usernameChanged && newVpnPassword.isEmpty {
                // Never silently rebind an earlier account's sealed credentials to a new username.
                try VpnVault.clear()
            } else if !newVpnPassword.isEmpty || !cleanTotp.isEmpty || removeTotp {
                bridge.isAuthenticatingBiometrics = true
                defer { bridge.isAuthenticatingBiometrics = false }
                try await VpnVault.update(
                    previousAccount: vpn.username,
                    newAccount: newVpn.username,
                    newPassword: newVpnPassword,
                    newTotpSecret: cleanTotp,
                    removeTotp: removeTotp
                )
            }
        }
        if gatewayChanged {
            bridge.clearVpnSession()
        }
        try LoginStore.save(newLogin)
        try LoginStore.saveVpnSettings(newVpn)
        bridge.refreshVpnSession(for: newVpn)
        saved = true
        notice = ""
    }

    private func forgetAll() {
        bridge.disconnect(signOutVpn: true)
        do {
            try LoginStore.forget()
            login = Login()
            vpn = VpnSettings()
            setupVpnPassword = ""
            setupTotpSecret = ""
            saved = false
            notice = ""
        } catch {
            notice = "Couldn’t remove the saved sign-in."
        }
    }

    // MARK: - Workspace

    @ViewBuilder
    private var workspace: some View {
        VStack(spacing: 0) {
            if voiceOver {
                Button("Connection options") { options = true }.frame(minHeight: 44)
            }
            ZStack {
                if app == .mosaic || opened.contains(.mosaic) {
                    page("Mosaic", port: 3200, shown: app == .mosaic)
                }
                if app == .progress || opened.contains(.progress) {
                    page("Progress", port: bridge.localPort, shown: app == .progress)
                }
            }
            .id(bridge.reloadToken)
        }
        .confirmationDialog("Connection", isPresented: $options) {
            ForEach(WorkspaceApp.allCases.filter { $0 != app }, id: \.self) { next in
                Button("Switch to \(next.title)") { selectApp(next) }
            }
            Button("Reload") {
                opened.removeAll()
                bridge.reloadToken = UUID()
            }
            Button("Disconnect", role: .destructive) {
                bridge.disconnect(signOutVpn: false)
            }
            if vpn.enabled {
                Button("Disconnect & Sign Out VPN", role: .destructive) {
                    bridge.disconnect(signOutVpn: true)
                }
            }
        }
        .onDisappear { options = false }
    }

    @ViewBuilder
    private func page(_ name: String, port: UInt16, shown: Bool) -> some View {
        if let url = URL(string: "http://127.0.0.1:\(port)/") {
            WebAppView(url: url, name: name, connected: bridge.status == "ready", shown: shown, showOptions: { options = true },
                       disconnect: { bridge.disconnect(signOutVpn: false) }, makeWebView: bridge.takeWebView) {
                bridge.record("\(name) loaded")
            }
            .opacity(shown ? 1 : 0)
            .allowsHitTesting(shown)
            .accessibilityHidden(!shown)
        }
    }
}

private struct AmbientLaunchBackground: View {
    let active: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drift = false

    var body: some View {
        ZStack {
            (colorScheme == .dark
                ? Color(red: 0.05, green: 0.06, blue: 0.10)
                : Color(uiColor: .systemGroupedBackground))
                .ignoresSafeArea()

            RadialGradient(
                colors: [
                    Color.indigo.opacity(colorScheme == .dark ? (active ? 0.34 : 0.22) : (active ? 0.16 : 0.10)),
                    .clear,
                ],
                center: drift ? UnitPoint(x: 0.30, y: 0.12) : UnitPoint(x: 0.70, y: 0.16),
                startRadius: 20,
                endRadius: 360
            )
            .ignoresSafeArea()

            RadialGradient(
                colors: [
                    Color.teal.opacity(colorScheme == .dark ? 0.14 : 0.07),
                    .clear,
                ],
                center: drift ? UnitPoint(x: 0.80, y: 0.86) : UnitPoint(x: 0.20, y: 0.82),
                startRadius: 10,
                endRadius: 320
            )
            .ignoresSafeArea()
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 7.0).repeatForever(autoreverses: true)) {
                drift = true
            }
        }
    }
}
