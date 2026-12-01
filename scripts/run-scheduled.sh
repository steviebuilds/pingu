#!/usr/bin/env bash
# Starts a prompt routine from schedules.json as a bot thread in Pingu, and records the
# thread in state/routines/<id>.json for the apps' Routines view. Used by install-timers.sh.
# The thread is tagged with the routine (pingu-send --routine): it sits in the owner's Routines view until it needs them
# (a routine with "deliver": "list" in schedules.json starts in its bot's list instead).
# Usage: run-scheduled.sh <id>
set -euo pipefail
. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
pingu_load_env
id="$1"
AWAY_FILE="${PINGU_AWAY_FILE:-$HOME/.pingu-away}"
AWAY_FILE="${AWAY_FILE/#\~/$HOME}"; AWAY_FILE="${AWAY_FILE/#\$HOME/$HOME}"; AWAY_FILE="${AWAY_FILE/#\${HOME\}/$HOME}"
[ -e "$AWAY_FILE" ] && [ "$id" = brief ] && exit 0
field() { jq -er --arg id "$id" --arg f "$1" '.[$id][$f]' "$PINGU_DATA/schedules.json"; }
bot=$(field bot); title=$(field title); prompt=$(field prompt)
# Optional per-routine model and effort; routines default to medium effort.
# jq -e prints "null" before failing on a missing field, so read optional fields with // empty.
opt() { jq -r --arg id "$id" --arg f "$1" '.[$id][$f] // empty' "$PINGU_DATA/schedules.json"; }
model=$(opt model); effort=$(opt effort); effort=${effort:-medium}
opts=(--effort "$effort"); [ -n "$model" ] && opts+=(--model "$model")
date=$(TZ="${PINGU_TZ:-UTC}" date '+%a %-d %b')
thread=$(printf '%s\n' "$prompt" | "$PINGU_ENGINE/bin/pingu-send" "$bot" --title "$title, $date" --routine "$id" --source schedule "${opts[@]}")
"$PINGU_ENGINE/scripts/record-routine.sh" "$id" "$thread" || true
