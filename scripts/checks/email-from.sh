#!/usr/bin/env bash
# Read-only check for scripts/remind-check.sh (remind-on --check): a message from a sender has arrived in a Google account since a time.
#
# Usage: email-from.sh <account-email-or-gws-alias> <sender> <since-ISO>
# <sender> is an address or domain fragment for Gmail's from: search (letters, digits and @ . _ + - only).
# Runs the Gmail search `from:<sender> after:<epoch of since-ISO>` through a Google Workspace CLI account runner (PINGU_GWS_RUNNER, called as `<runner> run <alias> gmail ...`).
# Exit 0 = at least one match; 1 = none; 2 = bad usage, unknown account or gws failed.
# Config: PINGU_GWS_RUNNER (the runner path; required), PINGU_GWS_REGISTRY (accounts file, default ~/.config/gws/accounts.json).
set -uo pipefail

USAGE="usage: email-from.sh <account-email-or-alias> <sender> <since-ISO>"
[ $# -eq 3 ] || { echo "$USAGE" >&2; exit 2; }
account="$1"; sender="$2"; since="$3"
[[ "$sender" =~ ^[A-Za-z0-9@._+-]+$ ]] || { echo "email-from: sender '$sender' has characters outside letters, digits and @ . _ + -" >&2; exit 2; }
since_ts=$(date -d "$since" +%s 2>/dev/null) || { echo "email-from: can't read the time '$since'" >&2; exit 2; }

GWS="${PINGU_GWS_RUNNER:-}"
[ -n "$GWS" ] || { echo "email-from: set PINGU_GWS_RUNNER to the gws account runner" >&2; exit 2; }
registry="${PINGU_GWS_REGISTRY:-$HOME/.config/gws/accounts.json}"
alias=$(jq -r --arg a "$account" '.accounts | to_entries[] | select(.key == $a or .value.email == $a) | .key' "$registry" 2>/dev/null | head -n 1)
[ -n "$alias" ] || { echo "email-from: no gws account for '$account'" >&2; exit 2; }

params=$(jq -nc --arg q "from:$sender after:$since_ts" '{userId: "me", q: $q, maxResults: 1}')
out=$(timeout 25 "$GWS" run "$alias" gmail users messages list --params "$params" 2>/dev/null) || { echo "email-from: gws failed for $alias" >&2; exit 2; }
n=$(jq -r '.messages | length // 0' <<< "$out" 2>/dev/null) || { echo "email-from: can't read the gws reply" >&2; exit 2; }
[ "${n:-0}" -ge 1 ]
