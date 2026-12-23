#!/usr/bin/env bash
# Portable subset for machines without Xcode, WebRTC or CryptoKit.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
core="$root/Packages/OtoniKit/Sources/OtoniCore"
tests="$root/Packages/OtoniKit/Tests/OtoniCoreTests"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
sources=( "$core"/{Constants,PairingInvite,Messages,VoiceCapture,RemoteControls,SwipeLexicon,InputSequencer,SessionPolicy}.swift )
if [[ ${1:-} == bench ]]; then
    swiftc -swift-version 5 -O "${sources[@]}" "$root/tools/StopBenchmark.swift" -o bench
    ./bench "${2:-20}"
    exit
fi
swiftc -frontend -parse "$root"/Apps/iOS/Sources/*.swift "$root"/Apps/Shared/Account/*.swift
swiftc -frontend -parse "$root"/Apps/Mac/Sources/*.swift "$root"/Apps/Mac/Sources/UI/*.swift "$root"/Apps/Shared/Account/*.swift
mkdir -p Sources/OtoniCore Tests/OtoniCoreTests
cat > Package.swift <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "OtoniCore", targets: [
    .target(name: "OtoniCore"),
    .testTarget(name: "OtoniCoreTests", dependencies: ["OtoniCore"])
], swiftLanguageModes: [.v5])
SWIFT
cp "${sources[@]}" Sources/OtoniCore/
cp "$tests"/{BrowserWire,PairingLink,VoiceCapture,RemoteControls,InputSequencer,SessionPolicy}Tests.swift Tests/OtoniCoreTests/
if [[ ${1:-} == blood ]]; then
    out="$root/.build/blood/native"
    set -- -D C3_BLOOD -I "$out" "$out/libC3Blood.a"
    swift test -Xswiftc -DC3_BLOOD -Xswiftc "-I$out" -Xlinker "$out/libC3Blood.a"
else
    set --
    swift test
fi

# Type-check and drive the real coordinator with deterministic transport doubles.
grep -vE '^(import UIKit|import OtoniCore|@preconcurrency import WebRTC)' \
    "$root/Apps/iOS/Sources/HostConnection.swift" > HostConnection.swift
swiftc -swift-version 5 -parse-as-library HostConnection.swift "$root/tools/tests/TransportHarness.swift" \
    "$core"/{Messages,Constants,SessionPolicy}.swift "$@" -o transport
./transport
