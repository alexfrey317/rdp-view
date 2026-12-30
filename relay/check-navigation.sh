#!/usr/bin/env bash
set -eu
binary=$(mktemp)
trap 'unlink "$binary"' EXIT
for test in relay/navigation*.test.swift; do
    swiftc ios-app/Sources/RelayNavigation.swift ios-app/Sources/RelayConnection.swift "$test" -o "$binary"
    "$binary"
done
