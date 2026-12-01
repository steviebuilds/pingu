#!/bin/bash
# Archives the iOS app and uploads it to TestFlight (internal testing only). Runs on the build
# Mac (PINGU_BUILD_HOST) from the deploy copy; scripts/deploy-apps.sh calls it. The App Store
# Connect API key comes from the file PINGU_ASC_ENV names (ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH;
# a leading ~/ is this Mac's home), never the repo. The team comes from Config/Local.xcconfig.
# Usage: PINGU_ASC_ENV=<file> Tools/testflight.sh <build-number>
set -euo pipefail
cd "$(dirname "$0")/.."
build="$1"
asc_env="${PINGU_ASC_ENV:-}"
[ -n "$asc_env" ] || { echo "FAILED: PINGU_ASC_ENV isn't set (pingu.env): the App Store Connect API key file on this Mac"; exit 1; }
asc_env="${asc_env/#\~\//$HOME/}"
[ -f "$asc_env" ] || { echo "FAILED: $asc_env (PINGU_ASC_ENV) doesn't exist on this Mac"; exit 1; }
# shellcheck source=/dev/null
. "$asc_env"
auth=(-allowProvisioningUpdates -authenticationKeyPath "$ASC_KEY_PATH"
      -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")

Tools/xcodegen.sh
team=$(sed -n 's/^PINGU_APPLE_TEAM_ID *= *//p' Config/Local.xcconfig | tr -d '[:space:]')
[ -n "$team" ] || { echo "FAILED: PINGU_APPLE_TEAM_ID is empty in Config/Local.xcconfig (pingu.env), so the app can't be signed for TestFlight"; exit 1; }
rm -rf build/Pingu-ios.xcarchive build/testflight
mkdir -p build
cp Tools/ExportOptions-TestFlight.plist build/ExportOptions-TestFlight.plist
/usr/libexec/PlistBuddy -c "Set :teamID $team" build/ExportOptions-TestFlight.plist
Tools/gui-build.sh ios-archive -project Pingu.xcodeproj -scheme PinguiOS -configuration Release \
  -destination generic/platform=iOS -derivedDataPath build/DerivedData \
  -archivePath build/Pingu-ios.xcarchive CURRENT_PROJECT_VERSION="$build" "${auth[@]}" archive
[ -d build/Pingu-ios.xcarchive ] || { echo "FAILED: archive failed"; exit 1; }

# Export with destination=upload sends the build straight to App Store Connect.
code=0
Tools/gui-run.sh ios-upload "/usr/bin/xcodebuild -exportArchive -archivePath build/Pingu-ios.xcarchive \
  -exportOptionsPlist build/ExportOptions-TestFlight.plist -exportPath build/testflight \
  $(printf ' %q' "${auth[@]}")" || code=$?
grep -E "error:|Upload succeeded|Uploaded|EXPORT (SUCCEEDED|FAILED)|No suitable application" build/logs/ios-upload.log | tail -20 || true
exit $code
