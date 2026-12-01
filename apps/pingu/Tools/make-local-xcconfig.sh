#!/bin/bash
# Writes Config/Local.xcconfig: the Apple team, bundle ID prefix, copyright and default server address
# the apps are built with (see Config/Local.xcconfig.example). Each key comes from the environment when
# it is set there, else from the data dir's pingu.env (crew.env when there is no pingu.env). The data dir is
# $PINGU_DATA_DIR, else $PINGU_CREW_DIR, else ~/.pingu. Fails when PINGU_BUNDLE_PREFIX ends up empty.
# Usage: Tools/make-local-xcconfig.sh [output file, default Config/Local.xcconfig]
set -euo pipefail
app="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$app/Config/Local.xcconfig}"
keys="PINGU_APPLE_TEAM_ID PINGU_BUNDLE_PREFIX PINGU_DEFAULT_SERVER_URL PINGU_COPYRIGHT"

data="${PINGU_DATA_DIR:-${PINGU_CREW_DIR:-$HOME/.pingu}}"
conf=""
for f in "$data/pingu.env" "$data/crew.env"; do
  if [ -f "$f" ]; then conf="$f"; break; fi
done

value() {
  if [ -n "${!1+x}" ]; then printf '%s' "${!1}"; return; fi
  [ -n "$conf" ] || return 0
  (set +eu; . "$conf" >/dev/null 2>&1; printf '%s' "${!1:-}")
}

fail() { echo "FAILED: $*" >&2; exit 1; }
tmp="$out.tmp.$$"
trap 'rm -f "$tmp"' EXIT
{
  if [ -n "$conf" ]; then from="the environment and $(basename "$conf")"; else from="the environment"; fi
  echo "// Written by Tools/make-local-xcconfig.sh from $from. Gitignored."
  for key in $keys; do
    v="$(value "$key")"
    case "$v" in *$'\n'*) fail "$key has a line break in it" ;; esac
    case "$key" in
      PINGU_BUNDLE_PREFIX)
        [ -n "$v" ] || fail "PINGU_BUNDLE_PREFIX isn't set. Put it in pingu.env or the environment (e.g. PINGU_BUNDLE_PREFIX=com.example), or copy Config/Local.xcconfig.example to Config/Local.xcconfig."
        [[ "$v" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$ ]] || fail "PINGU_BUNDLE_PREFIX must look like com.example (letters, digits, hyphens and dots)" ;;
      PINGU_APPLE_TEAM_ID)
        [ -z "$v" ] || [[ "$v" =~ ^[A-Z0-9]{10}$ ]] || fail "PINGU_APPLE_TEAM_ID must be the 10-character team ID from developer.apple.com" ;;
    esac
    # external: "//" starts a comment in .xcconfig files and "/$()/" expands to "//". sed, not ${v//…}:
    # macOS's bash 3.2 keeps the backslashes that pattern needs.
    echo "$key = $(printf '%s' "$v" | sed 's#//#/$()/#g')"
  done
} >"$tmp"
mv "$tmp" "$out"
trap - EXIT
echo "Wrote $out (bundle prefix $(value PINGU_BUNDLE_PREFIX))"
