#!/bin/bash
# Diagnostics tests: NexusLog file rotation/export and ConnectionTracker events.
# Queue it through Quad (AGENTS.md); don't run it beside Tools/build.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
arch="$(uname -m)"
mkdir -p build
xcrun swiftc -swift-version 5 -module-name DiagnosticsTests -target "$arch-apple-macos14.0" \
    Sources/Diagnostics/NexusLog.swift Tests/Diagnostics/main.swift -o build/diagnostics-tests
build/diagnostics-tests
