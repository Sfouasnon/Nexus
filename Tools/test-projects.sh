#!/bin/bash
# CompanionRouting project loading tests: CR's project list, the Load as is answers
# (200/409/400/502) and the show links, then the same client against
# Tools/mock-companionrouting.py. Never talks to a real Companion.
# Queue it through Quad (AGENTS.md); don't run it beside Tools/build.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
arch="$(uname -m)"
mkdir -p build
xcrun swiftc -swift-version 5 -module-name ProjectsTests -target "$arch-apple-macos14.0" \
    Sources/Projects/CompanionRouting.swift Tests/Projects/main.swift -o build/projects-tests
port=$((18000 + RANDOM % 1000))
mockdir="$(mktemp -d)"
python3 Tools/mock-companionrouting.py --port "$port" --dir "$mockdir" > build/mock-companionrouting.log 2>&1 &
mock=$!
trap 'kill $mock 2>/dev/null; rm -rf "$mockdir"' EXIT
for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$port/api/projects" && break; sleep 0.1; done
CR_MOCK_URL="http://127.0.0.1:$port" build/projects-tests
