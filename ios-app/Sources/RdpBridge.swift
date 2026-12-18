import Foundation

@MainActor
final class RdpBridge: ObservableObject {
    @Published var status: String = "idle"
    @Published var localPort: UInt16 = 0
    @Published var reloadToken = UUID()

    private(set) var deck = false
    private var timer: Timer?

    var connectionError: String {
        if deck {
            switch status {
            case "error: Deck bridge timeout": return "Windows signed in, but the Deck bridge didn’t open."
            case "error: Deck renderer unavailable": return "The Deck renderer stopped on Windows."
            case let s where s.hasPrefix("error: active_stage"):
                return "Deck disconnected while reading the RDP display."
            case let s where s.hasPrefix("error: read_pdu") || s.hasPrefix("error: tls write"):
                return "The RDP connection to Deck was interrupted."
            default: break
            }
        }
        return "Connection failed. Check your VPN, workstation and sign-in."
    }

    // Keep the web view mounted across a temporary virtual channel interruption.
    var hasWorkspace: Bool {
        if deck { return status == "ready" }
        return localPort != 0 && (status == "ready" || status == "waiting for windows bridge")
    }

    func connect(host: String, port: UInt16, domain: String, username: String, password: String, deck: Bool) {
        self.deck = deck
        status = "connecting"
        localPort = 0

        let rc = host.withCString { h in
            username.withCString { u in
                password.withCString { p in
                    domain.withCString { d in
                        rdpview_start(h, port, u, p, d, deck ? 3191 : 3190, 0)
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
            let next = String(cString: raw)
            if status != next { status = next }
        }
        if !deck && status == "ready" && localPort == 0 {
            localPort = rdpview_local_port()
        }
    }
}
