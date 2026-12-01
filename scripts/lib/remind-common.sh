#!/usr/bin/env bash
# Sourced by scripts/remind-check.sh and scripts/remind-fire.sh: the reminder file, its state directory and how an entry is read.
#
# The caller has sourced lib/paths.sh and set DRY (0 or 1) and NOW (epoch seconds) before sourcing this, then calls remind_open_state.
# Reminder file (state/remind.tsv, override REMIND_FILE), tab-separated, "#" comments and blank lines ignored:
#   <added ISO> <expires ISO with offset> <check timeout seconds or -> <trigger> <bot-id> <thread-id or -> <brief path:
#   relative to the data dir, or absolute> <extra pingu-send flags or ->
# The trigger is event:<bash glob> (fired by scripts/remind-fire.sh when an event key matches, case-insensitively, the whole
# key) or check:<command> (run by scripts/remind-check.sh; exit 0 = true). The flags column is split on spaces.
# Add lines with remind-on. The key of an entry is the sha1 of its raw line.
#
# State in REMIND_STATE (default state/remind): done.log, expired.log, giveup.log, bad.log, fail.log, pending.log (event
# entries whose send failed, retried by remind-check), events.log (every event fired), last.tsv (latest check result per
# entry), reported.log (give-ups remind-check has reported), .lock (shared by every send, expiry note and pending retry;
# with_lock takes it with flock -w REMIND_LOCK_WAIT, default 30), .run.lock (one remind-check pass at a time).
# Overridable: REMIND_FILE, REMIND_STATE, DAILY_DIR, PINGU_SEND, REMIND_LOCK_WAIT, PINGU_ENV_FILE, PINGU_TZ.
#
# parse_entry <raw line> sets: ENTRY_OK (1 when the line is usable), expires_iso, expires_ts, tmo, kind (event or check),
# trigger_body, bot, thread, brief, flagstr, name, brief_path, key.

pingu_load_env
REMIND_FILE="${REMIND_FILE:-$PINGU_DATA/state/remind.tsv}"
REMIND_STATE="${REMIND_STATE:-$PINGU_DATA/state/remind}"
DAILY_DIR="${DAILY_DIR:-$PINGU_DATA/memory/daily}"
PINGU_SEND="${PINGU_SEND:-$PINGU_ENGINE/bin/pingu-send}"
TZ_NAME="${PINGU_TZ:-UTC}"
STEP_STATE="$REMIND_STATE"

remind_open_state() { mkdir -p "$REMIND_STATE" "$DAILY_DIR"; }
in_log() { [ -f "$REMIND_STATE/$1" ] && grep -q -- "^$2	" "$REMIND_STATE/$1"; }
finished() { in_log done.log "$1" || in_log expired.log "$1" || in_log giveup.log "$1"; }
fmt_time() { TZ="$TZ_NAME" date -d "@$1" '+%a %d %b %H:%M'; }
hhmm() { TZ="$TZ_NAME" date -d "@$1" +%H:%M; }
iso_now() { date -u -d "@$NOW" +%FT%TZ; }
record() { [ "$DRY" = 1 ] || printf '%s\t%s\t%s\t%s\n' "$2" "$(iso_now)" "$3" "$4" >> "$REMIND_STATE/$1"; }
daily() { printf -- '- %s %s: %s\n' "$(hhmm "$NOW")" "$1" "$2" >> "$DAILY_DIR/$(TZ="$TZ_NAME" date -d "@$NOW" +%F).md"; }
trigger_label() { if [ "$kind" = event ]; then echo "event: $trigger_body"; else echo check; fi; }

with_lock() {
  exec 8> "$REMIND_STATE/.lock"
  if ! flock -w "${REMIND_LOCK_WAIT:-30}" 8; then exec 8>&-; return 75; fi
  "$@"
  local rc=$?
  exec 8>&-
  return $rc
}

. "$PINGU_ENGINE/scripts/lib/step-send.sh"

parse_entry() {
  local line="$1" f trigger
  key=$(printf '%s' "$line" | sha1sum | cut -d' ' -f1)
  IFS=$'\x1f' read -ra f <<< "${line//$'\t'/$'\x1f'}"
  expires_iso="${f[1]:-}"; tmo="${f[2]:-}"; trigger="${f[3]:-}"; bot="${f[4]:-}"; thread="${f[5]:--}"; brief="${f[6]:-}"; flagstr="${f[7]:--}"
  [ -z "$thread" ] && thread=-; [ -z "$flagstr" ] && flagstr=-
  kind="${trigger%%:*}"; trigger_body="${trigger#*:}"
  expires_ts=$(date -d "$expires_iso" +%s 2>/dev/null) || expires_ts=""
  name=$(basename "$brief"); name="${name%.md}"
  case "$brief" in /*) brief_path="$brief" ;; *) brief_path="$PINGU_DATA/$brief" ;; esac
  ENTRY_OK=1
  [ -n "$expires_ts" ] && [ -n "$bot" ] && [ -n "$brief" ] && [ -n "$trigger_body" ] || ENTRY_OK=0
  case "$kind" in
    event) ;;
    check) [[ "$tmo" =~ ^[0-9]+$ ]] || ENTRY_OK=0 ;;
    *) ENTRY_OK=0 ;;
  esac
}

send_brief() {
  local line="$1" event="$2" who="$3" out
  STEP_SEND_PRE=(--owner)
  step_send "$bot" "$thread" "$flagstr" "Reminder: $name" "$brief_path" "$brief"
  if [ "$SEND_RC" = 0 ]; then
    out="${SEND_OUT//$'\n'/ }"
    record done.log "$key" "${out:--}" "$line"
    if [ -n "$event" ]; then daily "$who" "sent $name to $bot (${out:--}), event: $event"
    else daily "$who" "sent $name to $bot (${out:--}), check"; fi
    return 0
  fi
  return 1
}
