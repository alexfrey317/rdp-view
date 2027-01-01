#!/bin/bash
set -euo pipefail
{
cat <<'SWIFT'
import Foundation
final class Bridge {
    var localPort: UInt16 = 1234
    var status = "idle"
    var connectAttemptId: UInt64 = 7
SWIFT
sed -n '/    var hasWorkspace:/,/    func revealInteractiveAuth()/ { /    func revealInteractiveAuth()/!p; }' ios-app/Sources/RdpBridge.swift
cat <<'SWIFT'
    func test() {
        resumeAllowed = true
        retries = 7
        updateRecovery("ready", now: 0)
        updateRecovery("waiting for windows bridge", now: 0.1)
        status = "error: read_pdu: EOF"
        updateRecovery(status, now: 10)
        precondition(retryID == nil, "waiting was counted as connected")
        updateRecovery("ready", now: 20)
        updateRecovery(status, now: 30)
        precondition(retryID == 7)
    }
}
Bridge().test()
SWIFT
} | swift -
