import SwiftUI
import WebKit

/// Hosts the live ephemeral WKWebView when SAML sign-in needs manual input.
struct InteractiveVpnAuthSheet: View {
    let webView: WKWebView
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            HostedWebView(webView: webView)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("VPN Sign-In")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onCancel)
                    }
                }
        }
    }
}

struct HostedWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// Settings sheet for returning users to edit workstation/VPN credentials without cluttering launch.
struct ConnectionSettingsSheet: View {
    @Binding var login: Login
    @Binding var vpn: VpnSettings
    let onSave: (
        _ login: Login,
        _ vpn: VpnSettings,
        _ vpnPassword: String,
        _ totpSecret: String,
        _ removeTotp: Bool
    ) async throws -> Void
    let onClearVpnSession: () -> Void
    let onForgetAll: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draftLogin: Login
    @State private var draftVpn: VpnSettings
    @State private var vpnPassword = ""
    @State private var totpSecret = ""
    @State private var removeTotp = false
    @State private var saving = false
    @State private var errorMessage = ""
    @State private var confirmForget = false
    @State private var hasWarmSession = false

    init(
        login: Binding<Login>,
        vpn: Binding<VpnSettings>,
        onSave: @escaping (
            _ login: Login,
            _ vpn: VpnSettings,
            _ vpnPassword: String,
            _ totpSecret: String,
            _ removeTotp: Bool
        ) async throws -> Void,
        onClearVpnSession: @escaping () -> Void,
        onForgetAll: @escaping () -> Void
    ) {
        self._login = login
        self._vpn = vpn
        self.onSave = onSave
        self.onClearVpnSession = onClearVpnSession
        self.onForgetAll = onForgetAll
        self._draftLogin = State(initialValue: login.wrappedValue)
        self._draftVpn = State(initialValue: vpn.wrappedValue)
    }

    private var usernameChanged: Bool {
        draftVpn.username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            != vpn.username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var totpStatus: (valid: Bool, text: String)? {
        let trimmed = totpSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let parsed = TOTP.parse(trimmed) else {
            return (false, "Invalid Base32 key or otpauth://totp/ URI")
        }
        if vpnPassword.isEmpty && (!VpnVault.hasCredentials || usernameChanged) {
            return (false, "Enter a VPN password to save an authenticator secret")
        }
        return (true, "Valid \(parsed.digits)-digit authenticator key")
    }

    private var canSave: Bool {
        guard !saving else { return false }
        let cleanLogin = Login(
            host: draftLogin.host.trimmingCharacters(in: .whitespacesAndNewlines),
            domain: draftLogin.domain.trimmingCharacters(in: .whitespacesAndNewlines),
            username: draftLogin.username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: draftLogin.password
        )
        guard cleanLogin.valid && draftVpn.valid else { return false }
        if let totpStatus, !totpStatus.valid { return false }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Workstation (RDP)") {
                    TextField("Workstation hostname or IP", text: $draftLogin.host)
                        .textContentType(.URL)
                    TextField("Domain (optional)", text: $draftLogin.domain)
                    TextField("Username", text: $draftLogin.username)
                        .textContentType(.username)
                    SecureField("Password", text: $draftLogin.password)
                        .textContentType(.password)
                }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)

                Section {
                    Toggle("Built-in VPN", isOn: $draftVpn.enabled)
                    if draftVpn.enabled {
                        TextField("Gateway URL (https://vpn.example.com)", text: $draftVpn.gatewayURL)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                        TextField("VPN Email / Username", text: $draftVpn.username)
                            .keyboardType(.emailAddress)
                            .textContentType(.username)
                        SecureField(
                            VpnVault.hasCredentials && !usernameChanged
                                ? "VPN Password (saved — leave blank to keep)"
                                : "VPN Password",
                            text: $vpnPassword
                        )
                        .textContentType(.password)
                        if usernameChanged && VpnVault.hasCredentials && vpnPassword.isEmpty {
                            Text("Changing the VPN username will clear saved \(VpnVault.biometryLabel) credentials unless you enter a new password.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        if !removeTotp {
                            SecureField(
                                VpnVault.hasTotp ? "Authenticator Secret (saved — leave blank to keep)" : "Authenticator Secret (optional)",
                                text: $totpSecret
                            )
                            if let totpStatus {
                                Label(
                                    totpStatus.text,
                                    systemImage: totpStatus.valid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                                )
                                .font(.caption)
                                .foregroundStyle(totpStatus.valid ? .green : .red)
                            }
                        }
                        if VpnVault.hasTotp && totpSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Toggle("Remove saved authenticator secret", isOn: $removeTotp)
                        }
                    }
                } header: {
                    Text("Built-in VPN (AnyConnect / OpenConnect)")
                } footer: {
                    if draftVpn.enabled {
                        Text("VPN credentials are sealed with \(VpnVault.biometryLabel) and the Secure Enclave on this iPhone. Leave the password blank to keep existing credentials or sign in manually in the SSO window.")
                    } else {
                        Text("When disabled, RDPView connects directly over the active network or an external VPN app.")
                    }
                }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)

                if draftVpn.enabled && hasWarmSession {
                    Section("Active VPN Session") {
                        Button("Clear Cached VPN Session") {
                            onClearVpnSession()
                            hasWarmSession = false
                        }
                    }
                }

                if !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage).foregroundStyle(.red).font(.callout)
                    }
                }

                Section {
                    Button("Forget Saved Sign-In", role: .destructive) {
                        confirmForget = true
                    }
                    .disabled(saving)
                }
            }
            .navigationTitle("Connection Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await save() }
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
            .onAppear {
                hasWarmSession = VpnCookieCache.hasWarmSession(
                    forGateway: draftVpn.normalizedGateway,
                    username: draftVpn.username
                )
            }
            .confirmationDialog(
                "Remove all saved workstation and VPN credentials from this iPhone?",
                isPresented: $confirmForget,
                titleVisibility: .visible
            ) {
                Button("Forget Saved Sign-In", role: .destructive) {
                    onForgetAll()
                    dismiss()
                }
            }
        }
    }

    private func save() async {
        saving = true
        errorMessage = ""
        defer { saving = false }

        var cleanLogin = draftLogin
        cleanLogin.host = cleanLogin.host.trimmingCharacters(in: .whitespacesAndNewlines)
        cleanLogin.domain = cleanLogin.domain.trimmingCharacters(in: .whitespacesAndNewlines)
        cleanLogin.username = cleanLogin.username.trimmingCharacters(in: .whitespacesAndNewlines)

        var cleanVpn = draftVpn
        cleanVpn.gatewayURL = cleanVpn.gatewayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        cleanVpn.username = cleanVpn.username.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            try await onSave(cleanLogin, cleanVpn, vpnPassword, totpSecret, removeTotp)
            login = cleanLogin
            vpn = cleanVpn
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
