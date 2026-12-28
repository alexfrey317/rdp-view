import Foundation
import WebKit

private func statusChanged() {
    // A callback from an old session can only refresh the current session.
    Task { @MainActor in RdpBridge.current?.refresh() }
}

@MainActor
final class RdpBridge: ObservableObject {
    @Published var status: String = "idle"
    @Published var localPort: UInt16 = 0
    @Published var reloadToken = UUID()

    fileprivate static weak var current: RdpBridge?
    private var prepared: WKWebView?
    private var started = 0.0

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

    var connectionError: String {
        if status.hasPrefix("error: loopback bind") { return "Another app on this iPhone is using Mosaic’s port." }
        return "Connection failed. Check your VPN, workstation and sign-in."
    }

    // Keep the web view mounted across a temporary virtual channel interruption.
    var hasWorkspace: Bool {
        return localPort != 0 && (status == "ready" || status == "waiting for windows bridge")
    }

    func connect(host: String, port: UInt16, domain: String, username: String, password: String) {
        status = "connecting"
        localPort = 0
        started = ProcessInfo.processInfo.systemUptime
        Self.current = self

        let rc = host.withCString { h in
            username.withCString { u in
                password.withCString { p in
                    domain.withCString { d in
                        rdpview_start(h, port, u, p, d, statusChanged)
                    }
                }
            }
        }
        if rc != 0 {
            status = "error: invalid host or username"
            return
        }

        // Navigation waits for the authenticated channel. Only WebKit starts early.
        prepared = Self.makeWebView()
    }

    func disconnect() {
        Self.current = nil
        prepared = nil
        rdpview_stop()
        status = "idle"
        localPort = 0
    }

    fileprivate func refresh() {
        if let raw = rdpview_status() {
            defer { rdpview_free_string(raw) }
            let next = String(cString: raw)
            if status != next {
                let failed = next.hasPrefix("error")
                if failed || next == "disconnected" { prepared = nil }
                record(failed ? "failed" : next)
                status = next
            }
        }
        if status == "ready" && localPort == 0 {
            localPort = rdpview_local_port()
        }
    }
}
