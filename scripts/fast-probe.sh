#!/usr/bin/env bash
# Model-free fast probe: runs the "fast" checks in scripts/customer-checks.sh (sites, and any added in
# the data dir's customer-checks.local.sh) and delivers what is new at once, quiet hours and away mode included: a check
# that newly reports BROKEN gets its one lead-bot thread (quiet: the lead bot gets the owning lead fixing
# it), and an open issue whose thread already exists (the outage's one thread, see scripts/lib/customer-broken.sh)
# gets a "What changed:" update on Opus when anything changed, e.g. it reaches 2 hours without a verified fix
# (loud: "🚨 CUSTOMERS BROKEN: ...", which the server flags for the owner and pushes), its details changed, or a fast
# check passed ("Fixed" is posted in the thread). It never repeats an unchanged issue, and a waiting one stays
# silent: the hourly heartbeat does the repeats and reminders. Other lines wait in the shared state
# (state/customer) for the heartbeat. Meant for a 10-minute timer; about 7 s when all is well (checks run in
# parallel; a down site adds a 10 s retry). Skips its run while the heartbeat is running the checks.
# Usage: fast-probe.sh [--dry-run]
#   --dry-run runs the checks against a scratch copy of the state and prints what each thread would get.
# Overridable (env): CUSTOMER_STATE, CUSTOMER_CHECKS, PINGU_SEND, PINGU_NOTE, CB_LOUD_SECS, plus each check's own overrides.
set -uo pipefail

. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
pingu_load_env
PINGU_SEND="${PINGU_SEND:-$PINGU_ENGINE/bin/pingu-send}"
PINGU_NOTE="${PINGU_NOTE:-$PINGU_ENGINE/bin/pingu-note}"
CB_STATE="${CUSTOMER_STATE:-$PINGU_DATA/state/customer}"
DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1
mkdir -p "$CB_STATE"
if [ "$DRY" = 1 ]; then
  scratch=$(mktemp -d); trap 'rm -rf "$scratch"' EXIT
  cp -r "$CB_STATE"/. "$scratch"/ 2>/dev/null; CB_STATE="$scratch"
fi

exec 9>"$CB_STATE/.run-lock"
flock -n 9 || exit 0

# shellcheck source=lib/customer-broken.sh
. "$PINGU_ENGINE/scripts/lib/customer-broken.sh"
check() { local id="$1" speed="$2" secs="$3"; shift 3; [ "$speed" = fast ] && cb_add "$id" "$secs" "$@"; return 0; }
# shellcheck source=customer-checks.sh
. "${CUSTOMER_CHECKS:-$PINGU_ENGINE/scripts/customer-checks.sh}"
cb_run_all
cb_hold
exec 9>&-
date +%s > "$CB_STATE/.probe-completed"

# What is new: issues with no thread get one; a thread whose issues changed (or fixed) is updated. Everything else waits for the heartbeat.
if [ ${#cb_new[@]} -gt 0 ]; then
  intro="The fast probe (every 10 minutes) found customers newly broken: $(for k in "${cb_new[@]}"; do IFS=$'\t' read -r since check what d < "$CB_STATE/open/$k" 2>/dev/null && printf '%s; ' "$what"; done)"
else
  intro="The fast probe (every 10 minutes) found these customer alarms with no thread yet."
fi
CB_ERR_FILE="$CB_STATE/probe.err"
if [ "$DRY" = 1 ]; then
  CB_DRY=1 CB_DRY_MSG=1 cb_deliver changes "$intro"
  exit 0
fi
cb_deliver changes "$intro"
if [ ${#cb_info[@]} -gt 0 ]; then cb_lines+=("${cb_info[@]}"); cb_hold; fi   # for the heartbeat's digest
if [ ${#cb_errs[@]} -gt 0 ]; then
  # The heartbeat raises open issues within the hour anyway; say why this one came late.
  for e in "${cb_errs[@]}"; do printf '%s fast probe: %s\n' "$(date -u +%FT%TZ)" "${e:0:300}" >> "$CB_STATE/probe.err"; done
  tail -n 100 "$CB_STATE/probe.err" > "$CB_STATE/probe.err.tmp" && mv "$CB_STATE/probe.err.tmp" "$CB_STATE/probe.err"
  exit 1
fi
exit 0
