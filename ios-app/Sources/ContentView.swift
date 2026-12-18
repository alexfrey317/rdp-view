import SwiftUI

struct ContentView: View {
    @StateObject private var bridge = RdpBridge()
    @AppStorage("desktop_mode") private var desktop = true
    @State private var login = Login()
    @State private var saved = false
    @State private var remember = true
    @State private var notice = ""
    @State private var loaded = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if bridge.hasWorkspace {
                workspace
                    .overlay(alignment: .top) {
                        if bridge.status != "ready" {
                            ProgressView("Reconnecting…")
                                .padding().background(.regularMaterial, in: Capsule())
                                .allowsHitTesting(false)
                        }
                    }
            } else {
                signIn
            }
        }
        .tint(.indigo)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            do {
                if let stored = try LoginStore.load() {
                    login = stored
                    saved = true
                }
            } catch {
                notice = "Couldn’t read Keychain. Sign in again."
            }
        }
        .overlay {
            if phase != .active { Color(uiColor: .systemBackground).ignoresSafeArea() }
        }
    }

    private var busy: Bool {
        !["idle", "disconnected"].contains(bridge.status) && !bridge.status.hasPrefix("error")
    }

    private var signIn: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 12) {
                    Image(systemName: "desktopcomputer")
                        .font(.largeTitle)
                        .foregroundStyle(.white)
                        .frame(width: 72, height: 72)
                        .background(.indigo.gradient, in: RoundedRectangle(cornerRadius: 21))
                    Text("RDPView").font(.largeTitle.bold())
                }.padding(.top, 36)

                if saved {
                    Label("Saved sign-in", systemImage: "lock.fill").foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        TextField("Workstation", text: $login.host)
                        Divider()
                        TextField("Domain (optional)", text: $login.domain)
                        Divider()
                        SecureField("Username", text: $login.username).textContentType(.username)
                        Divider()
                        SecureField("Password", text: $login.password).textContentType(.password)
                        Divider()
                        Toggle("Remember on this iPhone", isOn: $remember)
                    }
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(18)
                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 18))
                    .disabled(busy)
                }
                if !notice.isEmpty { Text(notice).font(.callout).foregroundStyle(.secondary) }
                if busy {
                    HStack { ProgressView(); Text(bridge.status.capitalized) }
                    Button("Cancel") { bridge.disconnect() }
                } else {
                    if bridge.status.hasPrefix("error") {
                        Text("Connection failed. Check your VPN, workstation and sign-in.")
                            .font(.callout).foregroundStyle(.red)
                    }
                    Picker("Connect to", selection: $desktop) {
                        Text("Deck").tag(true)
                        Text("Progress").tag(false)
                    }.pickerStyle(.segmented)
                    if desktop {
                        Text("Shows your Windows desktop over RDP. Other open windows may be visible.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button(action: connect) {
                        Text(desktop ? "Connect to Deck" : "Connect to Progress").font(.headline).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!login.valid)
                    if saved {
                        Button("Forget sign-in", role: .destructive) {
                            do {
                                try LoginStore.forget()
                                login = Login()
                                saved = false
                                notice = ""
                            } catch { notice = "Couldn’t remove the saved sign-in." }
                        }.font(.callout)
                    }
                }
            }
            .frame(maxWidth: 440).padding(24).frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .scrollDismissesKeyboard(.interactively)
    }

    private func connect() {
        login.host = login.host.trimmingCharacters(in: .whitespacesAndNewlines)
        login.domain = login.domain.trimmingCharacters(in: .whitespacesAndNewlines)
        login.username = login.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard login.valid else { return }
        notice = ""
        if remember && !saved {
            do {
                try LoginStore.save(login)
                saved = true
            } catch {
                notice = "Keychain couldn’t save this login. Turn off Remember to connect once."
                return
            }
        }
        bridge.connect(host: login.host, port: 3389, domain: login.domain,
                       username: login.username, password: login.password, desktop: desktop)
        if !saved { login.password = "" }
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Label(bridge.desktop ? "Deck · Remote Desktop" : "Progress",
                      systemImage: bridge.desktop ? "desktopcomputer" : "checkmark.circle")
                    .font(.headline)
                Spacer()
                Menu {
                    if !bridge.desktop {
                        Button { bridge.reloadToken = UUID() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                    }
                    Button(role: .destructive) { bridge.disconnect() } label: {
                        Label("Disconnect", systemImage: "power")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                }.accessibilityLabel("Connection options")
            }.padding(.horizontal, 10)
            Divider()
            if bridge.desktop {
                DeckDesktop()
            } else if let url = URL(string: "http://127.0.0.1:\(bridge.localPort)/") {
                WebAppView(url: url).id(bridge.reloadToken)
            }
        }
    }
}
