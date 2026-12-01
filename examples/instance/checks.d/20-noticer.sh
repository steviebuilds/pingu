#!/usr/bin/env bash
# stage: early
# timeout: 150
# The noticer as a heartbeat check. It needs a notice.json in the data dir (see docs/KNOWLEDGE.md) and `PINGU_GWS_RUNNER` (see pingu.env.example) for Workspace sources.
# The pass is model-free, bounded to 120 s, and starts detached read-only readers; it prints nothing when nothing changed.
# Immediate findings go to the lead bot from the reader itself; quiet hours and away mode hold them in the outbox, filed below.
set -uo pipefail
. "$PINGU_ENGINE/scripts/lib/hb-check.sh"; hb_init

quiet=$QUIET; away=$AWAY; hour=$HOUR
NSTATE="${NOTICE_STATE:-$PINGU_DATA/state/notice}"
notice_cmd=(node "$PINGU_ENGINE/scripts/notice/notice.mjs")
notice_args=(pass); [ "$DRY" = 1 ] && notice_args+=(--dry-run)
notice_out=$(NOTICE_QUIET=$quiet NOTICE_AWAY=$away NOTICE_STATE="$NSTATE" \
  QUIET_FROM="${QUIET_FROM:-22}" QUIET_TO="${QUIET_TO:-7}" \
  timeout 120 "${notice_cmd[@]}" "${notice_args[@]}" 2>>"$STATE/notice.err") || true
if [ -f "$STATE/notice.err" ]; then tail -n 200 "$STATE/notice.err" > "$STATE/notice.err.tmp" && mv "$STATE/notice.err.tmp" "$STATE/notice.err"; fi
if [ "$DRY" = 0 ] && [ -n "$notice_out" ]; then
  printf '%s\n' "$notice_out" | sed "s/^/$(date -u +%FT%TZ) /" >> "$STATE/notice.log"
  tail -n 200 "$STATE/notice.log" > "$STATE/notice.log.tmp" && mv "$STATE/notice.log.tmp" "$STATE/notice.log"
fi
if [ "$DRY" = 0 ] || [ "${NOTICE_APPLY:-0}" = 1 ]; then
  # Queue-tier findings: "<business><TAB>- date noticer: title (where) [N-id]" become queue lines.
  # Moved aside first so a reader finishing at the same moment starts a fresh file.
  if [ -s "$NSTATE/queue-pending.txt" ] && mv "$NSTATE/queue-pending.txt" "$NSTATE/queue-pending.work" 2>/dev/null; then
    while IFS=$'\t' read -r qbiz qline; do
      [[ "$qbiz" =~ ^[a-z0-9-]+$ ]] && [[ "$qline" == "- "* ]] && hb_queue "$qbiz" "$qline"
    done < "$NSTATE/queue-pending.work"
    rm -f "$NSTATE/queue-pending.work"
  fi
  # Immediate findings the reader could not send (quiet hours, away, or pingu-send failed). The outbox
  # is a directory: <run>.md (the message) and <run>.meta, written by the noticer from sanitised text.
  # Only exact meta lines count: "urgent=1" and "title=N-xxxxxx — ..." (reader text never reaches them
  # except as the flattened, capped title). Filed once the owner can be told, or at once when a deadline is within 12 h.
  if ls "$NSTATE"/outbox/*.meta > /dev/null 2>&1; then
    if { [ "$quiet" = 0 ] && [ "$away" = 0 ]; } || grep -qx 'urgent=1' "$NSTATE"/outbox/*.meta; then
      archived="$NSTATE/outbox-archive/$(date -u +%Y%m%dT%H%M%S)"
      titles=$(grep -h '^title=N-[0-9a-f]\{6\} — ' "$NSTATE"/outbox/*.meta | sed 's/^title=//' | cut -c1-90 | paste -sd';' -)
      grep -qx 'urgent=1' "$NSTATE"/outbox/*.meta && hb_urgent
      if mkdir -p "$archived" && mv "$NSTATE"/outbox/* "$archived"/ 2>/dev/null; then
        hb_digest "Noticer: undelivered findings in $archived/ ($titles). Each .md file has the quotes and the draft for its owner; nothing has been sent to anyone."
      fi
    fi
  fi
  # An outbox file without its partner (a .md with no .meta, or the reverse) older than 2 minutes means a
  # write was cut short. File it too, so the finding is not stranded; no title is known.
  if [ "$quiet" = 0 ] && [ "$away" = 0 ] && [ -d "$NSTATE/outbox" ]; then
    orphans=()
    for f in "$NSTATE"/outbox/*.md; do
      [ -e "$f" ] && [ ! -e "${f%.md}.meta" ] && [ -n "$(find "$f" -mmin +2 2>/dev/null)" ] && orphans+=("$f")
    done
    for f in "$NSTATE"/outbox/*.meta; do
      [ -e "$f" ] && [ ! -e "${f%.meta}.md" ] && [ -n "$(find "$f" -mmin +2 2>/dev/null)" ] && orphans+=("$f")
    done
    if [ ${#orphans[@]} -gt 0 ]; then
      archived="$NSTATE/outbox-archive/$(date -u +%Y%m%dT%H%M%S)-orphans"
      if mkdir -p "$archived" && mv "${orphans[@]}" "$archived"/ 2>/dev/null; then
        hb_digest "Noticer: ${#orphans[@]} incomplete outbox file(s) moved to $archived/ (a finding may be in there; look at them)."
      fi
    fi
  fi
  # Daily digest: the first non-quiet run from 07:00 in the owner's time zone moves the day's digest findings aside.
  ndate=$(TZ="$PINGU_TZ" date +%F)
  if [ "$quiet" = 0 ] && [ "$away" = 0 ] && [ "$hour" -ge 7 ] && [ -s "$NSTATE/digest.md" ] && grep -q '[^[:space:]]' "$NSTATE/digest.md" \
     && [ "$(cat "$NSTATE/.digest-day" 2>/dev/null)" != "$ndate" ]; then
    ndig="$NSTATE/digest-$ndate.md"
    ncount=$(grep -c '^### \[[a-z0-9-]* · [0-9-]*\] N-[0-9a-f]\{6\} — ' "$NSTATE/digest.md")
    if mv "$NSTATE/digest.md" "$ndig" 2>/dev/null; then
      echo "$ndate" > "$NSTATE/.digest-day"
      hb_digest "Noticer daily digest: $ncount items in $ndig (not urgent)"
    fi
  fi
fi
[ "$DRY" = 1 ] && [ -n "$notice_out" ] && hb_report NOTICE "$notice_out"
exit 0
