import Foundation

@MainActor
final class RdpBridge: ObservableObject {
    @Published var status: String = "idle"
    @Published var localPort: UInt16 = 0
    @Published var reloadToken = UUID()

    private(set) var desktop = false
    private var timer: Timer?

    // Keep the web view mounted across a temporary virtual channel interruption.
    var hasWorkspace: Bool {
        if desktop { return status == "ready" }
        return localPort != 0 && (status == "ready" || status == "waiting for windows bridge")
    }

    func connect(host: String, port: UInt16, domain: String, username: String, password: String, desktop: Bool) {
        self.desktop = desktop
        status = "connecting"
        localPort = 0

        let rc = host.withCString { h in
            username.withCString { u in
                password.withCString { p in
                    domain.withCString { d in
                        rdpview_start(h, port, u, p, d, 3190, desktop ? 1 : 0)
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
        if !desktop && status == "ready" && localPort == 0 {
            localPort = rdpview_local_port()
        }
    }
}
