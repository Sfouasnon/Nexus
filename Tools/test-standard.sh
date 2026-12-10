#!/bin/bash
# Video standard tests: name parsing across ATEM and HyperDeck spellings, the review plan
# (blockers, skips, unchanged rows) and the standards offered.
# Queue it through Quad (AGENTS.md); don't run it beside Tools/build.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
arch="$(uname -m)"
mkdir -p build
xcrun swiftc -swift-version 5 -module-name StandardTests -target "$arch-apple-macos14.0" \
    Sources/Standard/VideoStandard.swift Sources/HyperDeck/Kit/HyperDeckVideoStandard.swift Tests/Standard/main.swift -o build/standard-tests
build/standard-tests
