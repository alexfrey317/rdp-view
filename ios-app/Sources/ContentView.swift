import SwiftUI
import WebKit

struct WebAppView: UIViewRepresentable {
    let url: URL
    let reloadToken: UUID

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let web = WKWebView(frame: .zero, configuration: config)
        web.allowsBackForwardNavigationGestures = true
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if webView.url?.port != url.port || context.coordinator.lastToken != reloadToken {
            context.coordinator.lastToken = reloadToken
            webView.load(URLRequest(url: url))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var lastToken: UUID?
    }
}

struct ContentView: View {
    @StateObject private var bridge = RdpBridge()
    @AppStorage("rdp_host") private var host = ""
    @AppStorage("rdp_domain") private var domain = ""
    @AppStorage("rdp_username") private var username = ""
    @AppStorage("rdp_default_app") private var defaultAppRaw = TargetApp.progress.rawValue
    @State private var password = KeychainStore.load()

    var body: some View {
        if bridge.isReady, let url = URL(string: "http://127.0.0.1:\(bridge.localPort)/") {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Picker("App", selection: Binding(
                        get: { bridge.selectedApp },
                        set: { bridge.switchApp($0) }
                    )) {
                        ForEach(TargetApp.allCases) { app in
                            Text(app.rawValue).tag(app)
                        }
                    }
                    .pickerStyle(.segmented)

                    Button {
                        bridge.reloadToken = UUID()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }

                    Button(role: .destructive) {
                        bridge.disconnect()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial)

                WebAppView(url: url, reloadToken: bridge.reloadToken)
                    .ignoresSafeArea(edges: .bottom)
            }
        } else {
            NavigationStack {
                Form {
                    Section("Workstation (RDP over TCP 3389)") {
                        TextField("Host or IP", text: $host)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Domain (optional)", text: $domain)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Username", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password)
                    }

                    Section("Open App") {
                        Picker("Target", selection: $defaultAppRaw) {
                            ForEach(TargetApp.allCases) { app in
                                Text("\(app.rawValue) (:\(app.defaultPort))").tag(app.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    Section {
                        Button("Connect") {
                            KeychainStore.save(password)
                            let target = TargetApp(rawValue: defaultAppRaw) ?? .progress
                            bridge.connect(
                                host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                                port: 3389,
                                domain: domain.trimmingCharacters(in: .whitespacesAndNewlines),
                                username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                                password: password,
                                app: target
                            )
                        }
                        .disabled(host.isEmpty || username.isEmpty || password.isEmpty)

                        if bridge.status != "idle" {
                            HStack {
                                Text("Status")
                                Spacer()
                                Text(bridge.status)
                                    .foregroundStyle(bridge.status.hasPrefix("error") ? .red : .secondary)
                            }
                            Button("Cancel", role: .destructive) {
                                bridge.disconnect()
                            }
                        }
                    }
                }
                .navigationTitle("RDPView")
            }
        }
    }
}
