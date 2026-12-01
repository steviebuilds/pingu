#!/usr/bin/env bash
# Sourced by scripts/due-check.sh and scripts/remind-check.sh: sending a brief through pingu-send and the failure bookkeeping.
#
# The caller defines PINGU_SEND, STEP_STATE (its state directory) and record <log> <key> <third field> <raw line>,
# and has already read the file's entries. Functions:
#   step_send <bot> <thread|-> <flagstr|-> <title> <brief-path> <brief-label>
#     runs `pingu-send <bot> --source bot:<lead bot> ${STEP_SEND_PRE[@]} --title <title> [--thread <id>] <flags> < brief`.
#     A missing or empty brief counts as a failure (exit 66). Sets SEND_RC, SEND_OUT (the thread id, one line)
#     and SEND_ERR (the first useful stderr line, at most 200 characters).
#   step_failed <key> <line> <has-window 0|1>
#     after a failed step_send: records it in fail.log and counts the failures for the key; gives up
#     (giveup.log, never retried) on pingu-send exit 2 (bad usage), exit 3 (turn limit), or, with no window, after
#     5 failures. Sets FAIL_N and FAIL_KIND: usage, turnlimit, count (given up), repeat (2 or more failures, still
#     retrying) or none.
# STEP_SEND_PRE: extra pingu-send options placed after --source (the reminder dispatcher passes --owner).

step_send() {
  local bot="$1" thread="$2" flagstr="$3" title="$4" brief_path="$5" brief_label="$6" err_file args extra
  err_file=$(mktemp "$STEP_STATE/.err.XXXXXX")
  if [ ! -s "$brief_path" ]; then
    SEND_RC=66; SEND_OUT=""; echo "brief file missing or empty: $brief_label" > "$err_file"
  else
    args=("$bot" --source "bot:${PINGU_LEAD_BOT:-chief-of-staff}" ${STEP_SEND_PRE[@]+"${STEP_SEND_PRE[@]}"} --title "$title")
    [ "$thread" != - ] && args+=(--thread "$thread")
    if [ "$flagstr" != - ]; then read -ra extra <<< "$flagstr"; args+=("${extra[@]}"); fi
    SEND_OUT=$("$PINGU_SEND" "${args[@]}" < "$brief_path" 2> "$err_file" 8>&-); SEND_RC=$?
  fi
  SEND_ERR=$(grep -v ' earlier turns from ' "$err_file" | head -n 1 | tr '\t\r' '  ' | cut -c1-200)
  rm -f "$err_file"
}

step_failed() {
  local key="$1" line="$2" has_window="$3"
  record fail.log "$key" "$SEND_RC" "${SEND_ERR:-no error output}"
  FAIL_N=$(grep -c -- "^$key	" "$STEP_STATE/fail.log")
  FAIL_KIND=none
  if [ "$SEND_RC" = 2 ]; then
    FAIL_KIND=usage; record giveup.log "$key" "$SEND_RC" "$line"
  elif [ "$SEND_RC" = 3 ]; then
    FAIL_KIND=turnlimit; record giveup.log "$key" "$SEND_RC" "$line"
  elif [ "$has_window" = 0 ] && [ "$FAIL_N" -ge 5 ]; then
    FAIL_KIND=count; record giveup.log "$key" "$SEND_RC" "$line"
  elif [ "$FAIL_N" -ge 2 ]; then
    FAIL_KIND=repeat
  fi
}
