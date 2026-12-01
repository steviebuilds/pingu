#!/usr/bin/env bash
# Helpers for checks.d scripts (see checks.d/README.md). Source it from a check:
#   . "$PINGU_ENGINE/scripts/lib/hb-check.sh"; hb_init
# The heartbeat exports PINGU_ENGINE, PINGU_DATA, PINGU_DATA_DIR and PINGU_ENV_FILE to every check.
# hb_init loads pingu.env (the heartbeat does not export its keys) and re-asserts the time zone the heartbeat settled on.
# hb_digest, hb_urgent, hb_queue, hb_dry_digest, hb_dry_wake and hb_report print the protocol lines the heartbeat reads from a
# check's stdout (nothing else should reach it); hb_new_ids prints the ids not seen before for a key and records
# them in $HEARTBEAT_STATE/<key>.seen (last 500 kept).


hb_init() {
  local away_file="${PINGU_AWAY_FILE-}"
  [ -n "${PINGU_ENV_FILE:-}" ] && [ -f "$PINGU_ENV_FILE" ] && . "$PINGU_ENV_FILE"
  [ -z "$away_file" ] || PINGU_AWAY_FILE="$away_file"
  PINGU_TZ="${HEARTBEAT_TZ:-UTC}"; export PINGU_TZ
  STATE="${HEARTBEAT_STATE:?hb_init: HEARTBEAT_STATE is not set (run through heartbeat.sh)}"
  DRY="${HEARTBEAT_DRY:-0}"; QUIET="${HEARTBEAT_QUIET:-0}"; AWAY="${HEARTBEAT_AWAY:-0}"; HOUR="${HEARTBEAT_HOUR:-00}"; hour="$HOUR"
}

hb_digest() { local t="$*"; t="${t//$'\n'/ }"; printf 'DIGEST: %s\n' "${t//$'\r'/ }"; }
hb_urgent() { if [ $# -gt 0 ]; then local t="$*"; t="${t//$'\n'/ }"; printf 'URGENT: %s\n' "${t//$'\r'/ }"; else echo URGENT; fi; }
hb_queue() { local t="$2"; t="${t//$'\n'/ }"; printf 'QUEUE: %s\t%s\n' "$1" "${t//$'\r'/ }"; }
hb_dry_digest() { local t="$*"; t="${t//$'\n'/ }"; printf 'DRY_DIGEST: %s\n' "${t//$'\r'/ }"; }
hb_dry_wake() { local l; while IFS= read -r l; do printf 'DRY_WAKE: %s\n' "$l"; done <<< "$1"; }
hb_report() { local l; while IFS= read -r l; do printf 'REPORT %s: %s\n' "$1" "$l"; done <<< "$2"; }

hb_new_ids() {
  local key="$1"; shift
  local seen="$STATE/$key.seen"
  touch "$seen"
  local id
  for id in "$@"; do
    grep -qxF "$id" "$seen" || { echo "$id"; echo "$id" >> "$seen"; }
  done
  tail -n 500 "$seen" > "$seen.tmp" && mv "$seen.tmp" "$seen"
}
