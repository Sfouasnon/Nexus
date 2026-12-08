#!/bin/bash
# Topology tests: compile Sources/Topology + Tests/Topology with swiftc, then run the
# Swift engine against Topology/golden. Exit 0 only if every golden file matches byte
# for byte. Mismatching output lands in build/topology-actual/ for diffing.
#
# Queue it through Quad (AGENTS.md); don't run it beside Tools/build.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
arch="$(uname -m)"
mkdir -p build
rm -rf build/topology-actual
xcrun swiftc -swift-version 5 -module-name TopologyTests -target "$arch-apple-macos14.0" \
    Sources/Topology/*.swift Sources/Surface/*.swift Tests/Topology/*.swift -o build/topology-tests
build/topology-tests Topology build/topology-actual
