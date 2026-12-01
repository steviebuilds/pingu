#!/bin/bash
# Build and run Pingu on the build Mac. Run from the project dir.
# Usage: Tools/install-mac.sh [--debug-hooks | --restore]
# Plain: builds Release, installs it in /Applications and relaunches it if it was running.
# --debug-hooks: builds Debug, the only configuration with the remote-control hooks, and runs it
#   from build/ with them switched on. It's "Pingu Test" (orange TEST icon), so the installed
#   Pingu keeps running alongside it.
# --restore: quits the Debug build and leaves the installed app as it was. Always run
#   it when testing ends. Debug builds stay quiet: no notifications or capture shortcut unless
#   launched with -PinguDebugNotifications YES / -PinguDebugCapture YES.
#   --restore also runs Tools/tidy-builds.sh --mine: it unregisters and deletes this checkout's
#   test build, so no stale Pingu.app copy stays registered with LaunchServices.
set -euo pipefail
cd "$(dirname "$0")/.."
test_app="$(pwd -P)/build/DerivedData/Build/Products/Debug/Pingu Test.app"
if [ "${1:-}" = "--restore" ]; then
  pkill -f "^$test_app/" 2>/dev/null || true
  Tools/tidy-builds.sh --mine || true
  exit 0
fi
config=Release
[ "${1:-}" = "--debug-hooks" ] && config=Debug
# Sign with the App Store Connect API key when the Mac has it, so a build Mac whose Xcode isn't
# signed in to an Apple account can still fetch certificates and profiles.
auth=()
asc_env="${PINGU_ASC_ENV:-}"
asc_env="${asc_env/#\~\//$HOME/}"
if [ -n "$asc_env" ] && [ -f "$asc_env" ]; then
  # shellcheck source=/dev/null
  . "$asc_env"
  auth=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")
fi
Tools/xcodegen.sh
Tools/gui-build.sh "mac-$(echo "$config" | tr A-Z a-z)" -project Pingu.xcodeproj -scheme Pingu -configuration "$config" \
  -destination platform=macOS -derivedDataPath build/DerivedData -allowProvisioningUpdates -allowProvisioningDeviceRegistration ${auth[@]+"${auth[@]}"} build
if [ "$config" = Debug ]; then
  pkill -f "^$test_app/" 2>/dev/null && sleep 1 || true
  open "$test_app" --args -PinguDebugHooks YES
  echo "Debug build running with hooks. When done: Tools/install-mac.sh --restore"
else
  was_running=0
  pkill -f "^/Applications/Pingu.app/" 2>/dev/null && was_running=1 && sleep 1 || true
  rm -rf /Applications/Pingu.app
  cp -R build/DerivedData/Build/Products/Release/Pingu.app /Applications/
  touch /Applications/Pingu.app
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/Pingu.app || true
  killall Dock 2>/dev/null || true
  if [ "$was_running" = 1 ]; then open -a /Applications/Pingu.app; fi
fi
