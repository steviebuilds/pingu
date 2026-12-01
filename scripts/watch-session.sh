#!/usr/bin/env bash
# Watches one Claude Code session (e.g. an interactive thread on the Pingu host) and wakes a Pingu thread when it needs a look.
#
#   scripts/watch-session.sh <session-id> <pingu-thread-id> [label] [hours=4]
#
# No model runs while it watches. It polls every 2 minutes and wakes the lead bot in <pingu-thread-id> on:
#   error    an API error (usage limit, overload) in the session or its subagents
#   idle     no transcript writes for 20 minutes (finished, waiting on the owner, or stuck)
#   died     the session's claude process is gone
#   lowmem   the host's available memory under 1.5 GB
#   check    hourly progress check
# It stops after <hours>, or after an idle wake followed by another hour of silence.
set -euo pipefail

SESSION=${1:?session id}
THREAD=${2:?pingu thread id}
LABEL=${3:-$SESSION}
HOURS=${4:-4}
. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
pingu_load_env
LOG="$PINGU_DATA/state/watch/$SESSION.log"
mkdir -p "$(dirname "$LOG")"

TRANSCRIPT=$(ls ~/.claude*/projects/*/"$SESSION".jsonl 2>/dev/null | head -1)
[ -n "$TRANSCRIPT" ] || { echo "no transcript for $SESSION" >&2; exit 1; }
DIR="${TRANSCRIPT%.jsonl}"

declare -A OFFSET
now() { date +%s; }
START=$(now); END=$((START + HOURS * 3600)); LAST_CHECK=$START; IDLE_SINCE=0; LOWMEM=0

log() { echo "$(date -u +%FT%TZ) $*" >> "$LOG"; }

wake() {
  local kind=$1 detail=$2
  log "wake $kind: $detail"
  printf '%s\n' "Session watcher ($LABEL, session $SESSION): $kind. $detail" \
    "Check the transcript ($TRANSCRIPT and $DIR/subagents/), then tell the owner in a line or two how it's going. Only add NEEDS_OWNER if they must act. Don't reply NO_REPLY: this is the owner's thread." \
    | "$PINGU_ENGINE/bin/pingu-send" "${PINGU_LEAD_BOT:-chief-of-staff}" --thread "$THREAD" --source schedule --force >> "$LOG" 2>&1 || log "wake failed"
}

files() { echo "$TRANSCRIPT"; ls "$DIR"/subagents/*.jsonl 2>/dev/null || true; }

# Start from the current end of each file so only new errors count.
for f in $(files); do OFFSET[$f]=$(stat -c %s "$f"); done
log "watching $LABEL until $(date -u -d @$END +%FT%TZ)"

while [ "$(now)" -lt "$END" ]; do
  sleep 120
  errors=0; newest=0
  for f in $(files); do
    size=$(stat -c %s "$f"); off=${OFFSET[$f]:-0}
    if [ "$size" -gt "$off" ]; then
      n=$(tail -c +"$((off + 1))" "$f" | grep -c '"isApiErrorMessage":true' || true)
      errors=$((errors + n)); OFFSET[$f]=$size
    fi
    m=$(stat -c %Y "$f"); [ "$m" -gt "$newest" ] && newest=$m
  done
  quiet=$(( $(now) - newest ))
  avail=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)

  if [ "$errors" -gt 0 ]; then wake error "$errors new API error message(s)."; LAST_CHECK=$(now)
  elif ! pgrep -f -- "--resume=$SESSION" > /dev/null && [ "$quiet" -gt 300 ]; then
    wake died "The claude process for the session is gone and nothing has been written for $((quiet / 60)) min."; break
  elif [ "$avail" -lt 1536 ] && [ "$LOWMEM" -eq 0 ]; then wake lowmem "${PINGU_HOST_NAME:-The host} has ${avail} MB available."; LOWMEM=1
  elif [ "$quiet" -gt 1200 ]; then
    if [ "$IDLE_SINCE" -eq 0 ]; then wake idle "No transcript writes for $((quiet / 60)) min."; IDLE_SINCE=$(now); LAST_CHECK=$(now)
    elif [ $(( $(now) - IDLE_SINCE )) -gt 3600 ]; then log "still idle an hour after the idle wake; stopping"; break; fi
  else
    IDLE_SINCE=0
    if [ $(( $(now) - LAST_CHECK )) -ge 3600 ]; then wake check "Hourly progress check (last write $((quiet / 60)) min ago)."; LAST_CHECK=$(now); fi
  fi
  [ "$avail" -gt 2560 ] && LOWMEM=0
done
log "watcher stopped"
