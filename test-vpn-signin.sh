#!/bin/bash
# Run on macOS with a suspended biometric prompt, in-memory cache and local HTML.
set -euo pipefail
cd ios-app/Sources
{
sed '/^enum LoginStore {/,$d' Login.swift
sed '/^enum VpnVault {/,$d' VpnVault.swift
cat <<'SWIFT'
import Combine
enum LoginStore {
    static var data: Data?
    static func readRaw(_ key: String) throws -> Data? { data }
    static func writeRaw(_ key: String, data: Data) throws { self.data = data }
    static func deleteRaw(_ key: String) throws { data = nil }
}
enum VpnVault {
    static let biometryLabel = "Unlock"
    static let hasCredentials = true
    static var prompt: CheckedContinuation<VpnLoginApproval, Error>?
    static func approve(account: String) async throws -> VpnLoginApproval {
        try await withCheckedThrowingContinuation { prompt = $0 }
    }
    static func allow() {
        prompt!.resume(returning: VpnLoginApproval(account: "user", password: "", totpKey: nil))
        prompt = nil
    }
}
typealias CString = UnsafePointer<CChar>
var tunnelStarts = 0
var tunnelStatus = "connecting vpn"
func rdpview_start_with_vpn(_ h: CString, _ p: UInt16, _ u: CString, _ pw: CString, _ d: CString,
                            _ g: CString, _ c: CString, _ cb: () -> Void) -> Int { tunnelStarts += 1; return 0 }
func rdpview_start(_ h: CString, _ p: UInt16, _ u: CString, _ pw: CString, _ d: CString, _ cb: () -> Void) -> Int { fatalError() }
func rdpview_status() -> UnsafeMutablePointer<CChar>? { strdup(tunnelStatus) }
func rdpview_free_string(_ s: UnsafeMutablePointer<CChar>) { free(s) }
func rdpview_stop() {}
func rdpview_stop_keep_vpn() {}
func rdpview_stop_for_logout() -> UInt64 { 0 }
func rdpview_local_port() -> UInt16 { 1234 }
func rdpview_vpn_confirm_logout(_ id: UInt64, _ g: CString, _ c: CString) -> UnsafeMutablePointer<CChar>? { fatalError() }
func rdpview_vpn_sso_begin(_ g: CString) -> UnsafeMutablePointer<CChar>? {
    strdup(#"{"ok":true,"gateway_url":"https://vpn.invalid","login_url":"https://login.invalid"}"#)
}
func rdpview_vpn_sso_finish(_ args: CString...) -> UnsafeMutablePointer<CChar>? { fatalError() }
SWIFT
sed 's/view.load(URLRequest(url: loginURL))/view.loadHTMLString("<p>Local page<\/p>", baseURL: nil)/' VpnAuthController.swift
cat RdpBridge.swift
cat <<'SWIFT'

@MainActor func waitFor(_ message: String, _ ready: () -> Bool) async {
    let end = Date().addingTimeInterval(3)
    while !ready() {
        if Date() >= end { print("FAIL", message); exit(1) }
        await Task.yield()
    }
}
Task { @MainActor in
    let bridge = RdpBridge()
    let vpn = VpnSettings(enabled: true, gatewayURL: "https://vpn.invalid", username: "user")
    @MainActor func connect() {
        bridge.connect(host: "workstation", port: 3389, domain: "", username: "", password: "", vpn: vpn)
    }
    func cache(minutes: Int, user: String = "user") {
        VpnCookieCache.save(forGateway: vpn.gatewayURL, username: user, cookie: "test")
        var entry = try! JSONSerialization.jsonObject(with: LoginStore.data!) as! [String: Any]
        entry["savedAt"] = Date().timeIntervalSinceReferenceDate - Double(minutes * 60)
        LoginStore.data = try! JSONSerialization.data(withJSONObject: entry)
    }
    connect()
    await waitFor("sign-in page did not start during Face ID") {
        VpnVault.prompt != nil && bridge.activeAuthWebView != nil
    }
    precondition(bridge.stage == .unlock && !bridge.canRevealAuthPage && tunnelStarts == 0)
    VpnVault.prompt!.resume(throwing: VpnVaultError.cancelled)
    VpnVault.prompt = nil
    await waitFor("cancel did not tear down the page") { bridge.status == "idle" && bridge.activeAuthWebView == nil }
    cache(minutes: 10)
    connect()
    precondition(tunnelStarts == 1 && bridge.reusedVpnSession && VpnVault.prompt == nil)
    bridge.disconnect()
    cache(minutes: 30)
    connect()
    await waitFor("missing Face ID") { VpnVault.prompt != nil }
    precondition(tunnelStarts == 1 && !bridge.reusedVpnSession)
    VpnVault.allow()
    await waitFor("no session reuse after Face ID") { tunnelStarts == 2 }
    precondition(bridge.reusedVpnSession && bridge.activeAuthWebView == nil)
    tunnelStatus = "error: vpn auth expired"
    bridge.refresh()
    await waitFor("rejection did not fall back to sign-in") { bridge.canRevealAuthPage }
    precondition(VpnVault.prompt == nil && LoginStore.data == nil && !bridge.reusedVpnSession)
    bridge.disconnect()
    for (minutes, user) in [(481, "user"), (30, "other")] {
        cache(minutes: minutes, user: user)
        connect()
        await waitFor("missing prompt") { VpnVault.prompt != nil }
        VpnVault.allow()
        await waitFor("expected fresh sign-in") { bridge.canRevealAuthPage }
        precondition(tunnelStarts == 2)
        bridge.disconnect()
    }
    print("VPN sign-in and reconnect checks passed")
    exit(0)
}
RunLoop.main.run()
SWIFT
} | swift -
