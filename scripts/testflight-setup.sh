#!/usr/bin/env bash
# Makes sure the Pingu iOS app's TestFlight is set up for internal testing: an internal group
# (PINGU_TESTFLIGHT_GROUP, default "Pingu testers") that gets every new build automatically, with PINGU_TESTFLIGHT_TESTER in it. Safe to rerun;
# deploy-apps.sh runs it before each upload. Uses the asc CLI with this machine's App Store Connect
# API key (~/.asc). The iOS bundle ID is PINGU_IOS_BUNDLE, else PINGU_BUNDLE_PREFIX + ".pingu.ios";
# each setting comes from the environment, else pingu.env in the data dir. Neither has a default.
# Exits 3 if the App Store Connect app record doesn't exist yet (only the account holder can create it).
set -euo pipefail
. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
pingu_load_env
PREFIX="${PINGU_BUNDLE_PREFIX:-}"
BUNDLE="${PINGU_IOS_BUNDLE:-}"
BUNDLE="${BUNDLE:-${PREFIX:+$PREFIX.pingu.ios}}"
TESTER="${PINGU_TESTFLIGHT_TESTER:-}"
GROUP="${PINGU_TESTFLIGHT_GROUP:-Pingu testers}"
[ -n "$BUNDLE" ] || { echo "FAILED: no iOS bundle ID: set PINGU_BUNDLE_PREFIX in pingu.env (the app is <prefix>.pingu.ios)."; exit 1; }
[ -n "$TESTER" ] || { echo "FAILED: PINGU_TESTFLIGHT_TESTER isn't set in pingu.env (the App Store Connect login email that should get each build)."; exit 1; }

app=$(asc apps list --bundle-id "$BUNDLE" --output json | jq -r --arg b "$BUNDLE" '[.data[] | select(.attributes.bundleId == $b)][0].id // empty')
if [ -z "$app" ]; then
  echo "No App Store Connect app for $BUNDLE yet. Create it at appstoreconnect.apple.com (Apps, +, New App)."
  exit 3
fi

groups=$(asc testflight groups list --app "$app" --paginate --output json)
group=$(jq -r --arg g "$GROUP" '[.data[] | select(.attributes.name == $g and .attributes.isInternalGroup)][0].id // empty' <<<"$groups")
if [ -n "$group" ] && ! jq -e --arg id "$group" '.data[] | select(.id == $id) | .attributes.hasAccessToAllBuilds' <<<"$groups" >/dev/null; then
  echo "WARN: TestFlight group $GROUP doesn't get every build; new builds won't reach $TESTER until it does (App Store Connect, TestFlight, $GROUP, Automatic distribution)."
fi
if [ -z "$group" ]; then
  group=$(asc testflight groups create --app "$app" --name "$GROUP" --internal --access-all-builds --output json | jq -r '.data.id')
  echo "Created internal TestFlight group $GROUP (every new build goes to it automatically)."
fi

if ! asc testflight testers list --app "$app" --group "$group" --email "$TESTER" --output json | jq -e '.data | length > 0' >/dev/null; then
  if asc testflight testers add --app "$app" --email "$TESTER" --group "$group" --output json >/dev/null; then
    echo "Added $TESTER to $GROUP; Apple emails an invite to accept in the TestFlight app."
  else
    echo "WARN: couldn't add $TESTER to $GROUP; add them in App Store Connect (TestFlight, $GROUP, Testers)."
  fi
fi
echo "TestFlight: app $app, internal group $GROUP, tester $TESTER."
