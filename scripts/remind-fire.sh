#!/usr/bin/env bash
# Fires the event reminders (remind-on <event-pattern> ...) that match an event that has just happened.
#
# Usage: remind-fire.sh <event-key>
# e.g. remind-fire.sh "wifi:Hotel Lobby" (run on the host by a laptop's Wi-Fi hook, scripts/laptop-wifi/wifi-hook.sh).
# The key is any non-empty string without tabs or line breaks (exit 2 otherwise). Concurrent fires queue on a lock for up to
# 30 s (exit 1 if it isn't free by then, so the caller retries). The lock (state/remind/.lock) is the one remind-check takes
# around each of its sends, so a brief is never sent twice.
# Appends "<ISO> <key>" to state/remind/events.log, then sends every pending, unexpired "event:" entry whose glob matches the
# whole key (case-insensitive), exactly once: `pingu-send <bot> --source bot:<lead bot> --owner --title "Reminder: <brief>"
# [--thread <id>] <flags> < brief`, recorded in done.log and in memory/daily (naming the event). A send that fails stays pending:
# the hourly scripts/remind-check.sh retries it (pending.log) under the same give-up rules.
# Prints one line, "fired=N failed=M", and exits 0 (a give-up here is reported by the next remind-check pass). Entries past their expiry are left to remind-check's expiry note.
# Overridable for tests: REMIND_LOCK_WAIT, REMIND_FILE, REMIND_STATE, DAILY_DIR, PINGU_SEND, REMIND_NOW (epoch seconds), PINGU_ENV_FILE, PINGU_TZ.
set -uo pipefail

. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
NOW="${REMIND_NOW:-$(date +%s)}"
DRY=0
. "$PINGU_ENGINE/scripts/lib/remind-common.sh"

[ $# -eq 1 ] && [ -n "$1" ] || { echo "usage: remind-fire.sh <event-key>" >&2; exit 2; }
event="$1"
case "$event" in *$'\t'*|*$'\n'*|*$'\r'*) echo "remind-fire: the event key can't contain tabs or line breaks" >&2; exit 2 ;; esac

remind_open_state || exit 1
exec 8>"$REMIND_STATE/.lock"
flock -w "${REMIND_LOCK_WAIT:-30}" 8 || { echo "remind-fire: another fire held the lock for 30 s" >&2; exit 1; }
printf '%s\t%s\n' "$(iso_now)" "$event" >> "$REMIND_STATE/events.log"

fired=0; failed=0
if [ -f "$REMIND_FILE" ]; then
  shopt -s nocasematch
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed="${line#"${line%%[![:space:]]*}"}"
    { [ -z "$trimmed" ] || [[ "$trimmed" == \#* ]]; } && continue
    parse_entry "$line"
    [ "$ENTRY_OK" = 1 ] && [ "$kind" = event ] || continue
    finished "$key" && continue
    [ "$NOW" -le "$expires_ts" ] || continue
    [[ "$event" == $trigger_body ]] || continue
    if send_brief "$line" "$event" remind-fire; then
      fired=$((fired + 1))
    else
      failed=$((failed + 1))
      in_log pending.log "$key" || record pending.log "$key" "$event" "$name"
      step_failed "$key" "$line" 0
      case "$FAIL_KIND" in usage|turnlimit|count) daily remind-fire "GAVE UP sending the Reminder for $name to $bot (see state/remind/giveup.log)" ;; esac
    fi
  done < "$REMIND_FILE"
fi
echo "fired=$fired failed=$failed"
exit 0
