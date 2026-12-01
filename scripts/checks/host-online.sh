#!/usr/bin/env bash
# Read-only check for scripts/remind-check.sh (remind-on --check): a machine is online (or, with --offline, offline) on Tailscale.
#
# Usage: host-online.sh <tailscale-hostname> [--offline]
# Reads this machine's `tailscale status --json` (Self and Peer[].HostName / .Online). The hostname match is
# case-insensitive. Exit 0 = online (with --offline: offline); 1 = not; 2 = bad usage, unknown host or Tailscale unreadable.
set -uo pipefail

USAGE="usage: host-online.sh <tailscale-hostname> [--offline]"
host=""; want=true
for a in "$@"; do
  case "$a" in
    --offline) want=false ;;
    -*) echo "$USAGE" >&2; exit 2 ;;
    *) [ -z "$host" ] || { echo "$USAGE" >&2; exit 2; }; host="$a" ;;
  esac
done
[ -n "$host" ] || { echo "$USAGE" >&2; exit 2; }

json=$(timeout 15 tailscale status --json 2>/dev/null) || { echo "host-online: tailscale status failed" >&2; exit 2; }
online=$(jq -r --arg h "$host" '[.Self, (.Peer // {})[]] | map(select(.HostName != null and (.HostName | ascii_downcase) == ($h | ascii_downcase))) | if length == 0 then "unknown" else (.[0].Online | tostring) end' <<< "$json" 2>/dev/null) \
  || { echo "host-online: can't read the tailscale status" >&2; exit 2; }
[ "$online" = unknown ] && { echo "host-online: no machine called '$host' on the tailnet" >&2; exit 2; }
[ "$online" = "$want" ]
