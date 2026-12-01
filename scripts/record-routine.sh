#!/usr/bin/env bash
# Records the thread a routine just started, for the apps' Routines view (GET /api/routines).
# Usage: record-routine.sh <id> <threadId>
set -euo pipefail
. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
mkdir -p "$PINGU_DATA/state/routines"
jq -n --arg t "$2" --arg at "$(date -u +%FT%TZ)" '{threadId: $t, at: $at}' > "$PINGU_DATA/state/routines/$1.json.tmp"
mv "$PINGU_DATA/state/routines/$1.json.tmp" "$PINGU_DATA/state/routines/$1.json"
