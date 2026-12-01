#!/bin/bash
# Regenerates Pingu.xcodeproj with whichever xcodegen the build Mac has (Homebrew or ~/.local/bin).
# Writes Config/Local.xcconfig first when it is missing (Tools/make-local-xcconfig.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f Config/Local.xcconfig ] || Tools/make-local-xcconfig.sh
for x in /opt/homebrew/bin/xcodegen "$HOME/.local/bin/xcodegen"; do
  [ -x "$x" ] && exec "$x" generate >/dev/null
done
echo "FAILED: xcodegen isn't installed (brew install xcodegen)"; exit 1
