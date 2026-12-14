#!/bin/bash
# Rig State map checks: compile Sources/Topology + RigMap.swift + Tests/RigMap with swiftc and
# lay the fixture snapshot over hercules-rebuild. Exit 0 only if every check passes.
#
# Queue it through Quad (AGENTS.md); don't run it beside Tools/build.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
arch="$(uname -m)"
mkdir -p build
xcrun swiftc -swift-version 5 -module-name RigMapTests -target "$arch-apple-macos14.0" \
    Sources/Topology/*.swift Sources/Plant/Rig/RigMap.swift Tests/RigMap/main.swift -o build/rigmap-tests
build/rigmap-tests Topology
