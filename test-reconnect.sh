#!/bin/bash
# Exercise the bridge's retry policy without UIKit or a live VPN.
set -euo pipefail
{
cat <<'SWIFT'
import Foundation
final class Bridge {
    var localPort: UInt16 = 0
    var status = "idle"
    var connectAttemptId: UInt64 = 7
SWIFT
sed -n '/    var hasWorkspace:/,/    func revealInteractiveAuth()/ { /    func revealInteractiveAuth()/!p; }' ios-app/Sources/RdpBridge.swift
cat <<'SWIFT'
    func test() {
        resumeAllowed = true
        // A fresh SSO login drops the previous workspace before opening RDP.
        for failure in ["error: read_pdu: EOF", "error: active_stage process: decode"] {
            status = failure
            precondition(retryID == 7, "lost recovery after fresh sign-in")
            retries = 7
            precondition(retryID == nil)
            retries = 0
        }
        for failure in ["idle", "disconnected", "error: connect_finalize: denied",
                        "error: RDP session ended: logged off", "error: tls upgrade: certificate"] {
            status = failure
            precondition(retryID == nil)
        }
        status = "error: read_pdu: EOF"
        resumeAllowed = false
        precondition(retryID == nil)
        resumeAllowed = true
        localPort = 1234
        status = "error: tcp connect: timeout"
        precondition(retryID == 7)
    }
}
Bridge().test()
SWIFT
} | swift -
