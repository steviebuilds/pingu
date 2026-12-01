#!/bin/bash
# xcodebuild in the GUI session (SSH signing fails with errSecInternalComponent).
# Usage: Tools/gui-build.sh <log-name> <xcodebuild args...>
set -uo pipefail
cd "$(dirname "$0")/.."
name="$1"; shift
args=$(printf ' %q' "$@")
Tools/gui-run.sh "$name" "/usr/bin/xcodebuild$args"
code=$?
grep -E "error:|(BUILD|ARCHIVE) (SUCCEEDED|FAILED)" "build/logs/$name.log" | tail -40
exit $code
