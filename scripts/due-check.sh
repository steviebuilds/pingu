#!/usr/bin/env bash
# Model-free dispatcher for planned one-off steps ("send this brief to this bot at this time").
# Run by scripts/heartbeat.sh early on every tick (about hourly, at :01), so a step goes out on the
# first tick after its due time without any model having to notice a note. Quiet hours and away
# mode do NOT hold a send back: that is the whole point.
#
# Usage: due-check.sh [--dry-run]
#
# Due file (state/due.tsv, override DUE_FILE), tab-separated, "#" comments and blank lines ignored:
#   <due ISO with offset> <bot-id> <thread-id or -> <brief path: relative to the data dir, or absolute>
#   <extra pingu-send flags or -> <window-end ISO with offset, optional or ->
# The flags column is split on spaces: no quoting, so a flag value can't contain a space.
# Add lines with due-add. Editing a line makes it a new entry (the key is the sha1 of the raw line).
#
# A due line (due <= now) is sent once: `pingu-send <bot> --source bot:<lead bot> --title "Due: <brief>"
# [--thread <id>] <flags> < brief`. If now is past the window end it is not sent and is reported once
# (expired.log). A failed send (non-zero exit, or the brief file missing or empty) is logged in fail.log and
# retried on every tick until the window ends; from the second failure it is reported as URGENT on each tick.
# It is given up (giveup.log, one URGENT report, never retried) when pingu-send exits 2 (bad usage) or 3 (the thread is
# at its turn limit; a retry can't fix either), or, for an entry with no window end, after 5 failed sends so it can't
# report every hour forever.
#
# stdout contract for the heartbeat, one line per report: "URGENT: <text>" or "INFO: <text>".
# A successful send is silent on stdout (its line goes into memory/daily/<date>.md); --dry-run prints
# "INFO: [dry-run] would send ..." instead. Always exits 0, so the heartbeat carries on.
#
# State in DUE_STATE (default state/due): done.log, expired.log, giveup.log, bad.log, fail.log, .lock.
# --dry-run reads all of it and writes nothing (no lock, no send, no daily line).
# Overridable for tests: DUE_FILE, DUE_STATE, DAILY_DIR, PINGU_SEND, DUE_NOW (epoch seconds), PINGU_ENV_FILE, PINGU_TZ.
set -uo pipefail

. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
pingu_load_env
DUE_FILE="${DUE_FILE:-$PINGU_DATA/state/due.tsv}"
DUE_STATE="${DUE_STATE:-$PINGU_DATA/state/due}"
DAILY_DIR="${DAILY_DIR:-$PINGU_DATA/memory/daily}"
PINGU_SEND="${PINGU_SEND:-$PINGU_ENGINE/bin/pingu-send}"
TZ_NAME="${PINGU_TZ:-UTC}"
NOW="${DUE_NOW:-$(date +%s)}"
DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1

[ -f "$DUE_FILE" ] || exit 0

if [ "$DRY" = 0 ]; then
  mkdir -p "$DUE_STATE" "$DAILY_DIR" || exit 0
  exec 9>"$DUE_STATE/.lock"
  flock -n 9 || exit 0
fi

# in_log <log> <key>: the key is already in that log.
in_log() { [ -f "$DUE_STATE/$1" ] && grep -q -- "^$2	" "$DUE_STATE/$1"; }
fmt_time() { TZ="$TZ_NAME" date -d "@$1" '+%a %d %b %H:%M'; }
hhmm() { TZ="$TZ_NAME" date -d "@$1" +%H:%M; }
# record <log> <key> <third field> <raw line>: appends "<key> <now ISO> <third> <line>" (not in a dry run).
record() { [ "$DRY" = 1 ] || printf '%s\t%s\t%s\t%s\n' "$2" "$(date -u -d "@$NOW" +%FT%TZ)" "$3" "$4" >> "$DUE_STATE/$1"; }
STEP_STATE="$DUE_STATE"
. "$PINGU_ENGINE/scripts/lib/step-send.sh"

while IFS= read -r line || [ -n "$line" ]; do
  trimmed="${line#"${line%%[![:space:]]*}"}"
  { [ -z "$trimmed" ] || [[ "$trimmed" == \#* ]]; } && continue
  key=$(printf '%s' "$line" | sha1sum | cut -d' ' -f1)
  in_log done.log "$key" && continue
  in_log expired.log "$key" && continue
  in_log giveup.log "$key" && continue

  # \x1f is not whitespace, so empty fields survive the split (a tab would collapse).
  IFS=$'\x1f' read -ra f <<< "${line//$'\t'/$'\x1f'}"
  due_iso="${f[0]:-}"; bot="${f[1]:-}"; thread="${f[2]:--}"; brief="${f[3]:-}"; flagstr="${f[4]:--}"; until_iso="${f[5]:--}"
  [ -z "$thread" ] && thread=-; [ -z "$flagstr" ] && flagstr=-; [ -z "$until_iso" ] && until_iso=-

  due_ts=$(date -d "$due_iso" +%s 2>/dev/null) || due_ts=""
  until_ts=""
  [ "$until_iso" != - ] && { until_ts=$(date -d "$until_iso" +%s 2>/dev/null) || until_ts="bad"; }
  if [ -z "$due_ts" ] || [ -z "$bot" ] || [ -z "$brief" ] || [ "$until_ts" = bad ]; then
    in_log bad.log "$key" || { echo "INFO: Bad line in state/due.tsv, skipped: ${line//$'\t'/ | }"; record bad.log "$key" - "$line"; }
    continue
  fi
  [ "$due_ts" -le "$NOW" ] || continue

  name=$(basename "$brief"); name="${name%.md}"
  if [ -n "$until_ts" ] && [ "$NOW" -gt "$until_ts" ]; then
    echo "INFO: Due step missed its window, not sent: $bot $name (due $(fmt_time "$due_ts"), window ended $(fmt_time "$until_ts"))"
    record expired.log "$key" - "$line"
    continue
  fi

  case "$brief" in /*) brief_path="$brief" ;; *) brief_path="$PINGU_DATA/$brief" ;; esac
  if [ "$DRY" = 1 ]; then
    echo "INFO: [dry-run] would send $name to $bot$([ "$thread" = - ] || echo " (thread $thread)") flags: $flagstr (due $(fmt_time "$due_ts"))"
    continue
  fi

  step_send "$bot" "$thread" "$flagstr" "Due: $name" "$brief_path" "$brief"
  if [ "$SEND_RC" = 0 ]; then
    out="${SEND_OUT//$'\n'/ }"
    record done.log "$key" "${out:--}" "$line"
    printf -- '- %s due-check: sent %s to %s (%s), due %s\n' "$(hhmm "$NOW")" "$name" "$bot" "${out:--}" "$(hhmm "$due_ts")" \
      >> "$DAILY_DIR/$(TZ="$TZ_NAME" date -d "@$NOW" +%F).md"
  else
    errline="$SEND_ERR"; rc="$SEND_RC"
    has_window=0; [ -n "$until_ts" ] && has_window=1
    step_failed "$key" "$line" "$has_window"
    case "$FAIL_KIND" in
      usage) echo "URGENT: Due step rejected by pingu-send (bad usage), given up, not retried: $bot $name (error: ${errline:-exit 2})" ;;
      turnlimit) echo "URGENT: Due step refused, thread ${thread} is at its turn limit; not retried. Start a new thread with a handover summary and re-add the step with due-add: $bot $name (error: ${errline:-exit 3})" ;;
      count) echo "URGENT: Due step gave up after $FAIL_N failures: $bot $name (last error: ${errline:-exit $rc})" ;;
      repeat) echo "URGENT: Due step failed to send $FAIL_N times: $bot $name (last error: ${errline:-exit $rc})" ;;
    esac
  fi
done < "$DUE_FILE"
exit 0
