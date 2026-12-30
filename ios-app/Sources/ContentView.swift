import SwiftUI

private enum WorkspaceApp: String, CaseIterable {
    case mosaic, progress, relay
}

struct ContentView: View {
    @StateObject private var bridge = RdpBridge()
    @AppStorage("workspace") private var app: WorkspaceApp = UserDefaults.standard.object(forKey: "mobile_mosaic") as? Bool == false ? .progress : .mosaic
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var login = Login()
    @State private var saved = false
    @State private var remember = true
    @State private var notice = ""
    @State private var options = false
    @State private var loaded = false
    @State private var wasReady = false
    @State private var opened = Set<WorkspaceApp>()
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
                    connect()  // A home screen icon opens straight into its app.
                }
            } catch {
                notice = "Couldn’t read Keychain. Sign in again."
            }
        }
        .onOpenURL { url in
            if let next = WorkspaceApp(rawValue: url.host ?? "") { selectApp(next) }
        }
        .onChange(of: bridge.status) { _ in resume(active: phase == .active) }
        .onChange(of: phase) { resume(active: $0 == .active) }
        .overlay {
            if phase != .active { Color(uiColor: .systemBackground).ignoresSafeArea() }
        }
    }

    private func selectApp(_ next: WorkspaceApp) {
        if bridge.hasWorkspace { opened.insert(app) }
        app = next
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
                        Text(bridge.connectionError)
                            .font(.callout).foregroundStyle(.red)
                    }
                    if !voiceOver {
                        Text("Tap with two fingers to switch app, reload or disconnect.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button(action: connect) {
                        Text("Connect").font(.headline).frame(maxWidth: .infinity)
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

    // iOS drops the session while the app is in the background. Bring it back without a tap,
    // but only after a session that worked, so a rejected password is never retried.
    private func resume(active: Bool) {
        if bridge.status == "ready" { wasReady = true }
        if bridge.status == "idle" { wasReady = false }
        guard wasReady, saved, active,
              bridge.status == "disconnected" || bridge.status.hasPrefix("error") else { return }
        wasReady = false
        connect()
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
        opened.removeAll()
        bridge.connect(host: login.host, port: 3389, domain: login.domain,
                       username: login.username, password: login.password)
        if !saved { login.password = "" }
    }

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
                if app == .relay {
                    RelayView(active: phase != .background && bridge.status == "ready") { options = true }
                }
            }
            .id(bridge.reloadToken)
        }
        .confirmationDialog("Connection", isPresented: $options) {
            ForEach(WorkspaceApp.allCases.filter { $0 != app }, id: \.self) { next in
                Button("Switch to \(next.rawValue.capitalized)") { selectApp(next) }
            }
            Button("Reload") {
                opened.removeAll()
                bridge.reloadToken = UUID()
            }
            Button("Disconnect", role: .destructive) { bridge.disconnect() }
        }
        .onDisappear { options = false }
    }

    @ViewBuilder
    private func page(_ name: String, port: UInt16, shown: Bool) -> some View {
        if let url = URL(string: "http://127.0.0.1:\(port)/") {
            WebAppView(url: url, name: name, showOptions: { options = true },
                       disconnect: bridge.disconnect, makeWebView: bridge.takeWebView) {
                bridge.record("\(name) loaded")
            }
                .opacity(shown ? 1 : 0)
                .allowsHitTesting(shown)
                .accessibilityHidden(!shown)
        }
    }
}
