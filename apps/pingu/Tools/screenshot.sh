#!/bin/bash
# Snapshot the window via its debug hook (Debug build: Tools/install-mac.sh --debug-hooks).
# Usage: Tools/screenshot.sh /tmp/out.png
set -uo pipefail
cd "$(dirname "$0")/.."
out="$1"
rm -f "$out"
swift Tools/debug-note.swift snapshot "$out"
for _ in $(seq 1 20); do [ -s "$out" ] && exit 0; sleep 0.5; done
echo "no snapshot written"; exit 1
