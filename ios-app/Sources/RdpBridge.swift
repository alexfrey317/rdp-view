import Foundation
import Security

enum TargetApp: String, CaseIterable, Identifiable {
    case progress = "Progress"
    case deck = "Deck"

    var id: String { rawValue }

    var defaultPort: UInt16 {
        switch self {
        case .progress: return 3190
        case .deck: return 35826
        }
    }
}

@MainActor
final class RdpBridge: ObservableObject {
    @Published var status: String = "idle"
    @Published var localPort: UInt16 = 0
    @Published var selectedApp: TargetApp = .progress
    @Published var reloadToken = UUID()

    private var timer: Timer?

    var isReady: Bool {
        status == "ready" && localPort != 0
    }

    func connect(host: String, port: UInt16, domain: String, username: String, password: String, app: TargetApp) {
        selectedApp = app
        status = "connecting"
        localPort = 0

        let rc = host.withCString { h in
            username.withCString { u in
                password.withCString { p in
                    domain.withCString { d in
                        rdpview_start(h, port, u, p, d, app.defaultPort)
                    }
                }
            }
        }
        if rc != 0 {
            status = "error: invalid host or username"
            return
        }

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.poll()
            }
        }
    }

    func switchApp(_ app: TargetApp) {
        selectedApp = app
        rdpview_set_target_port(app.defaultPort)
        reloadToken = UUID()
    }

    func disconnect() {
        timer?.invalidate()
        timer = nil
        rdpview_stop()
        status = "idle"
        localPort = 0
    }

    private func poll() {
        if let raw = rdpview_status() {
            defer { rdpview_free_string(raw) }
            status = String(cString: raw)
        }
        localPort = rdpview_local_port()
    }
}

enum KeychainStore {
    private static let service = "com.alexfrey317.rdpview"
    private static let account = "rdp-password"

    static func save(_ password: String) {
        let data = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        SecItemAdd(item as CFDictionary, nil)
    }

    static func load() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
