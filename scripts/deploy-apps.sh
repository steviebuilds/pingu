#!/usr/bin/env bash
# Builds the Pingu apps on the build Mac from the engine checkout's latest commit and ships them: the Mac
# app is installed on the build Mac, the iPhone app goes to TestFlight (internal testing, arrives on
# the phone wherever it is). The build Mac is PINGU_BUILD_HOST in pingu.env (an SSH host alias, no
# default). The apps' Apple team, bundle IDs and default server come from the "# Apps" keys in
# pingu.env, passed on in the environment to apps/pingu/Tools/make-local-xcconfig.sh, which writes Config/Local.xcconfig.
# Refuses if apps/pingu has uncommitted changes, so what ships is always a commit. Each deploy is
# logged in state/pingu/deploys.log in the data dir.
# Usage: deploy-apps.sh [mac|ios|both|ios-local]   (default both)
#   ios        archive and upload to TestFlight; build number is the UTC time (YYYYMMDDHHMM)
#   ios-local  fallback: install over the cable/network with devicectl (phone unlocked, near the
#              build Mac; PINGU_IOS_DEVICE in pingu.env is its ID from `xcrun devicectl list devices`)
# PINGU_BUILD_HOST=<ssh alias> on the command line wins over pingu.env, for a one-off build elsewhere.
set -euo pipefail

. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
TARGET="${1:-both}"
CLI_HOST="${PINGU_BUILD_HOST:-}"
pingu_load_env
HOST="${CLI_HOST:-${PINGU_BUILD_HOST:-}}"
DIR="${PINGU_BUILD_DIR:-pingu-build/pingu}"
STATE="$PINGU_DATA/state/pingu"
case "$TARGET" in mac|ios|both|ios-local) ;; *) echo "usage: deploy-apps.sh [mac|ios|both|ios-local]" >&2; exit 2 ;; esac
[ -n "$HOST" ] || { echo "FAILED: PINGU_BUILD_HOST isn't set, so nothing was built. Put the build Mac's SSH host alias in pingu.env (PINGU_BUILD_HOST=my-mac)."; exit 1; }
mkdir -p "$STATE"
exec 9>"$STATE/deploy-apps.lock"
flock 9

changes=$(git -C "$PINGU_ENGINE" status --porcelain --untracked-files=all -- apps/pingu)
if [ -n "$changes" ]; then
  echo "FAILED: apps/pingu has uncommitted changes, so nothing was built. Commit or stash them first:"
  echo "$changes"
  exit 1
fi
head=$(git -C "$PINGU_ENGINE" rev-parse --short HEAD)

# Ship the committed tree, not the working copy.
tree=$(mktemp -d)
trap 'rm -rf "$tree"' EXIT
git -C "$PINGU_ENGINE" archive HEAD apps/pingu | tar -x -C "$tree"
echo "$head" > "$tree/apps/pingu/DEPLOYED_COMMIT"
"$tree/apps/pingu/Tools/make-local-xcconfig.sh" "$tree/apps/pingu/Config/Local.xcconfig" >/dev/null \
  || { echo "FAILED: couldn't write the apps' build settings (above), so nothing was built."; exit 1; }
prefix=$(sed -n 's/^PINGU_BUNDLE_PREFIX = //p' "$tree/apps/pingu/Config/Local.xcconfig")
export PINGU_IOS_BUNDLE="$prefix.pingu.ios"
# external: sourcing pingu.env has already expanded an unquoted ~ to this machine's home; make it ~
# again so it means the build Mac's home, where install-mac.sh and testflight.sh expand it.
ASC_ENV="${PINGU_ASC_ENV:-}"
case "$ASC_ENV" in "$HOME"/*) ASC_ENV="~/${ASC_ENV#"$HOME"/}" ;; esac
REMOTE_ENV="PINGU_ASC_ENV=$(printf %q "$ASC_ENV")"
if { [ "$TARGET" = ios ] || [ "$TARGET" = both ]; } && [ -z "$ASC_ENV" ]; then
  echo "FAILED: PINGU_ASC_ENV isn't set in pingu.env (the App Store Connect API key file on the build Mac, e.g. '~/.asc-api.env'), so nothing was built."
  exit 1
fi
if [ "$TARGET" = ios-local ]; then
  IPHONE="${PINGU_IOS_DEVICE:-}"
  [ -n "$IPHONE" ] || { echo "FAILED: PINGU_IOS_DEVICE isn't set in pingu.env (the phone's ID from 'xcrun devicectl list devices' on the build Mac), so nothing was built."; exit 1; }
fi

SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10)
if ! out=$("${SSH[@]}" "$HOST" 'xcodebuild -version' 2>&1); then
  echo "FAILED: the build Mac ($HOST, PINGU_BUILD_HOST in pingu.env) is unreachable or has no Xcode, so nothing was built: ${out##*$'\n'}"
  exit 1
fi
"${SSH[@]}" "$HOST" 'for i in $(seq 1 90); do pgrep -xq xcodebuild || exit 0; sleep 10; done; exit 3' || {
  rc=$?
  [ $rc -eq 3 ] && echo "FAILED: another xcodebuild has been running on $HOST for 15 minutes, so nothing was built." \
    || echo "FAILED: lost the connection to $HOST while waiting to build."
  exit 1
}

"${SSH[@]}" "$HOST" "mkdir -p ~/$DIR"
rsync -a -e "${SSH[*]}" --delete --exclude build --exclude DerivedData --exclude '*.xcodeproj' \
  "$tree/apps/pingu/" "$HOST:$DIR/"

log_deploy() {
  printf '%s %s %s\n' "$(date -u +%FT%TZ)" "$head" "$1" >> "$STATE/deploys.log"
}

if [ "$TARGET" = mac ] || [ "$TARGET" = both ]; then
  "${SSH[@]}" "$HOST" "cd ~/$DIR && $REMOTE_ENV Tools/install-mac.sh" 2>&1 | tail -3 \
    || { log_deploy "apps-mac-failed"; echo "FAILED: Mac build or install failed (output above)."; exit 1; }
  log_deploy "apps-mac"
  echo "Mac: $head installed in /Applications on $HOST (relaunched if it was running)."
fi

if [ "$TARGET" = ios ] || [ "$TARGET" = both ]; then
  "$PINGU_ENGINE/scripts/testflight-setup.sh" \
    || { log_deploy "apps-testflight-failed"; echo "FAILED: TestFlight isn't set up for Pingu (above), so nothing was uploaded."; exit 1; }
  build=$(date -u +%Y%m%d%H%M)
  "${SSH[@]}" "$HOST" "cd ~/$DIR && $REMOTE_ENV Tools/testflight.sh $build" 2>&1 | tail -6 \
    || { log_deploy "apps-testflight-failed"; echo "FAILED: TestFlight archive or upload failed (output above; full logs in ~/$DIR/build/logs/ios-*.log on $HOST)."; exit 1; }
  log_deploy "apps-testflight $build"
  echo "iPhone: $head uploaded to TestFlight as build $build. Apple processes it (about 10-30 min), then it reaches the testers' phones through TestFlight."
fi

if [ "$TARGET" = ios-local ]; then
  "${SSH[@]}" "$HOST" "set -o pipefail; cd ~/$DIR && Tools/xcodegen.sh \
    && Tools/gui-build.sh ios -project Pingu.xcodeproj -scheme PinguiOS -configuration Release \
       -destination generic/platform=iOS -derivedDataPath build/DerivedData \
       -allowProvisioningUpdates -allowProvisioningDeviceRegistration build 2>&1 | tail -2 \
    && xcrun devicectl device install app --device $(printf %q "$IPHONE") \
       build/DerivedData/Build/Products/Release-iphoneos/Pingu.app 2>&1 | tail -3" \
    || { log_deploy "apps-ios-failed"; echo "FAILED: iPhone build or install failed (is the phone unlocked and nearby?)."; exit 1; }
  log_deploy "apps-ios"
  echo "iPhone: $head installed."
fi

"${SSH[@]}" "$HOST" "cd ~/$DIR && Tools/tidy-builds.sh --refresh-notifications" 2>&1 | tail -6 \
  || echo "Note: tidying old Pingu build copies on $HOST failed; run Tools/tidy-builds.sh there."
