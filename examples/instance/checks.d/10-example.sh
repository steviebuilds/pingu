#!/usr/bin/env bash
# stage: mid
# timeout: 60
# An example heartbeat check. Copy it, rename it with a number prefix, make it executable and edit. See README.md in this folder.
set -u
: "${PINGU_ENGINE:?run through scripts/heartbeat.sh}"
. "$PINGU_ENGINE/scripts/lib/hb-check.sh"; hb_init

[ "$DRY" = 1 ] && { hb_dry_digest "example check ran (dry run: nothing was changed)"; exit 0; }

free_gb=$(df -Pk "$PINGU_DATA" | awk 'NR==2 {printf "%d", $4/1048576}')
if [ "${free_gb:-100}" -lt 5 ]; then
  for id in $(hb_new_ids data-disk-low "$(date +%F)"); do hb_digest "Only ${free_gb} GB free where the Pingu data folder lives."; done
fi
exit 0
