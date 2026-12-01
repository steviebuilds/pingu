#!/usr/bin/env bash
# Hourly pass over the event reminders (remind-on), called by scripts/heartbeat.sh after the customer checks.
# Model-free; quiet hours and away mode do NOT hold a send back.
#
# Usage: remind-check.sh [--dry-run]
#
# Event reminders ("event:<glob>" entries) are fired the moment an event happens by scripts/remind-fire.sh; this pass only
#   - retries an event entry whose send failed when it fired (pending.log), even past its expiry,
#   - sends the expiry note for an entry past its expiry that never fired (either kind), and
#   - reports once (an URGENT line, marked in reported.log) every give-up it hasn't reported yet, including those
#     remind-fire made.
# "check:<command>" entries are polled here: the command runs as `timeout <s> bash -c "<cmd>"` from the data dir, stdin
# /dev/null, one after another within a total budget (REMIND_BUDGET seconds, default 60; each check's timeout is capped at
# what is left of it, and the rest wait for the next pass).
# Exit 0 = the condition is true: the brief is sent once, `pingu-send <bot> --source bot:<lead bot> --owner
# --title "Reminder: <brief>" [--thread <id>] <flags> < brief` (done.log, plus a line in memory/daily naming the brief, not
# the command). Anything else (1 = false, 124 = timed out, 255 = ssh failed) means not yet. The latest result per entry is
# kept in last.tsv (remind-on --list shows it).
# Past its expiry an entry is not checked: the bot gets one short expiry note instead of the brief (expired.log).
# A failed send is logged in fail.log and retried on every pass; it is given up (giveup.log, one URGENT line, never
# retried) when pingu-send exits 2 or 3, or after 5 failed sends (scripts/lib/step-send.sh).
# Every send, expiry note and pending retry runs under the lock shared with remind-fire (.lock, flock -w 30, REMIND_LOCK_WAIT),
# taken around that one step only and never while a check command runs; a step that can't get it waits for the next pass.
#
# stdout contract for the heartbeat, one line per report: "URGENT: <text>" or "INFO: <text>"; a quiet pass prints nothing.
# A successful send is silent on stdout (its line goes into memory/daily); --dry-run prints
# "INFO: [dry-run] would send ..." instead. Always exits 0. A concurrent pass exits 0 at once (.run.lock).
# --dry-run runs the checks but writes nothing (no lock, no send, no daily line, no last.tsv).
# Overridable for tests: REMIND_FILE, REMIND_STATE, DAILY_DIR, PINGU_SEND, REMIND_NOW (epoch seconds), REMIND_BUDGET, REMIND_LOCK_WAIT, PINGU_ENV_FILE, PINGU_TZ.
set -uo pipefail

. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
NOW="${REMIND_NOW:-$(date +%s)}"
DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1
BUDGET="${REMIND_BUDGET:-60}"
. "$PINGU_ENGINE/scripts/lib/remind-common.sh"

[ -f "$REMIND_FILE" ] || exit 0

if [ "$DRY" = 0 ]; then
  remind_open_state || exit 0
  exec 9>"$REMIND_STATE/.run.lock"
  flock -n 9 || exit 0
fi

record_last() {
  [ "$DRY" = 1 ] && return 0
  local tmp="$REMIND_STATE/.last.tmp"
  { [ -f "$REMIND_STATE/last.tsv" ] && grep -v -- "^$1	" "$REMIND_STATE/last.tsv"; printf '%s\t%s\t%s\n' "$1" "$(iso_now)" "$2"; } > "$tmp" \
    && mv "$tmp" "$REMIND_STATE/last.tsv"
}

print_urgent() {
  local what="$1"
  case "$FAIL_KIND" in
    usage) echo "URGENT: $what rejected by pingu-send (bad usage), given up, not retried: $bot $name (error: ${SEND_ERR:-exit 2})" ;;
    turnlimit) echo "URGENT: $what refused, thread $thread is at its turn limit; not retried. Start a new thread with a handover summary and register it again with bin/remind-on: $bot $name (error: ${SEND_ERR:-exit 3})" ;;
    count) echo "URGENT: $what gave up after $FAIL_N failures: $bot $name (last error: ${SEND_ERR:-exit $SEND_RC})" ;;
    repeat) echo "URGENT: $what failed to send $FAIL_N times: $bot $name (last error: ${SEND_ERR:-exit $SEND_RC})" ;;
  esac
}

report_failure() {
  local what="$1" line="$2"
  step_failed "$key" "$line" 0
  print_urgent "$what"
  case "$FAIL_KIND" in
    usage|turnlimit|count)
      daily remind-check "GAVE UP sending the $what for $name to $bot (see state/remind/giveup.log)"
      record reported.log "$key" "$FAIL_KIND" - ;;
  esac
}

report_giveups() {
  [ -f "$REMIND_STATE/giveup.log" ] || return 0
  local row gkey grc gline
  while IFS= read -r row || [ -n "$row" ]; do
    gkey="${row%%$'\t'*}"
    [ -n "$gkey" ] || continue
    in_log reported.log "$gkey" && continue
    grc=$(printf '%s' "$row" | cut -f3)
    gline=$(printf '%s' "$row" | cut -f4-)
    parse_entry "$gline"
    key="$gkey"
    if [ "$DRY" = 1 ]; then echo "INFO: [dry-run] would report that the Reminder for $name to $bot was given up"; continue; fi
    SEND_RC="$grc"
    SEND_ERR=$(grep -- "^$gkey	" "$REMIND_STATE/fail.log" 2> /dev/null | tail -n 1 | cut -f4)
    FAIL_N=$(grep -c -- "^$gkey	" "$REMIND_STATE/fail.log" 2> /dev/null)
    case "$grc" in 2) FAIL_KIND=usage ;; 3) FAIL_KIND=turnlimit ;; *) FAIL_KIND=count ;; esac
    print_urgent "Reminder"
    record reported.log "$gkey" "$FAIL_KIND" -
  done < "$REMIND_STATE/giveup.log"
}

retry_pending() {
  finished "$key" && return 0
  in_log pending.log "$key" || return 0
  send_brief "$line" "$ev" remind-check || report_failure "Reminder" "$line"
}

send_expiry_note() {
  finished "$key" && return 0
  [ "$kind" = event ] && in_log pending.log "$key" && return 0
  local note out
  note=$(mktemp "$REMIND_STATE/.note.XXXXXX")
  printf 'Reminder expired: the %s `%s` never came true before %s %s. The brief was %s. Decide whether to tell the owner or register it again.\n' \
    "$([ "$kind" = event ] && echo "event pattern" || echo "check")" "$trigger_body" "$(fmt_time "$expires_ts")" "$TZ_NAME" "$brief" > "$note"
  STEP_SEND_PRE=()
  step_send "$bot" "$thread" "$flagstr" "Reminder expired: $name" "$note" "$note"
  rm -f "$note"
  if [ "$SEND_RC" = 0 ]; then
    out="${SEND_OUT//$'\n'/ }"
    record expired.log "$key" "${out:--}" "$line"
    daily remind-check "reminder for $name expired, told $bot (${out:--}), $(trigger_label)"
  else
    report_failure "Reminder expiry note" "$line"
  fi
}

send_check_brief() {
  finished "$key" && return 0
  send_brief "$line" "" remind-check || report_failure "Reminder" "$line"
}

cd "$PINGU_DATA" || exit 0
report_giveups
started=$(date +%s)
while IFS= read -r line || [ -n "$line" ]; do
  trimmed="${line#"${line%%[![:space:]]*}"}"
  { [ -z "$trimmed" ] || [[ "$trimmed" == \#* ]]; } && continue
  parse_entry "$line"
  finished "$key" && continue
  if [ "$ENTRY_OK" = 0 ]; then
    in_log bad.log "$key" || { echo "INFO: Bad line in state/remind.tsv, skipped: ${line//$'\t'/ | }"; record bad.log "$key" - "$line"; }
    continue
  fi

  if [ "$kind" = event ] && in_log pending.log "$key"; then
    ev=$(grep -- "^$key	" "$REMIND_STATE/pending.log" | tail -n 1 | cut -f3)
    if [ "$DRY" = 1 ]; then echo "INFO: [dry-run] would retry sending $name to $bot (event: $ev)"; continue; fi
    with_lock retry_pending
    continue
  fi

  if [ "$NOW" -gt "$expires_ts" ]; then
    if [ "$DRY" = 1 ]; then
      echo "INFO: [dry-run] would send an expiry note for $name to $bot (expired $(fmt_time "$expires_ts"))"
      continue
    fi
    with_lock send_expiry_note
    continue
  fi

  [ "$kind" = event ] && continue

  left=$(( BUDGET - ($(date +%s) - started) ))
  [ "$left" -ge 1 ] || continue
  limit="$tmo"; [ "$limit" -gt "$left" ] && limit="$left"
  timeout --kill-after=5 "$limit" bash -c "$trigger_body" < /dev/null > /dev/null 2>&1
  rc=$?
  record_last "$key" "$rc"
  [ "$rc" = 0 ] || continue

  if [ "$DRY" = 1 ]; then
    echo "INFO: [dry-run] would send $name to $bot$([ "$thread" = - ] || echo " (thread $thread)") flags: $flagstr, check"
    continue
  fi
  with_lock send_check_brief
done < "$REMIND_FILE"
exit 0
