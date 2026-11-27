#!/bin/sh
# Every Mac check in one command, so one approval covers the run: release build, unit tests, e2e against the
# real model, then the eval. Stops at the first failure except the eval, whose score is reported either way.
# Usage: scripts/mac-check.sh [--no-eval]
set -eu
cd "$(dirname "$0")/.."
echo "== swift build -c release"; swift build -c release
echo "== swift test"; swift test
echo "== e2e"; python3 -I scripts/acp.py e2e
if [ "${1:-}" != "--no-eval" ]; then
    echo "== eval"; python3 -I scripts/acp.py eval
fi
