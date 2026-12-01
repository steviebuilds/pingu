#!/usr/bin/env bash
# Read-only check for scripts/remind-check.sh (remind-on --check): a GitHub pull request is merged.
#
# Usage: pr-merged.sh <owner/repo> <number>
# Exit 0 = merged; 1 = still open or closed unmerged; 2 = bad usage or gh failed.
set -uo pipefail

{ [ $# -eq 2 ] && [[ "$1" == */* ]] && [[ "$2" =~ ^[0-9]+$ ]]; } || { echo "usage: pr-merged.sh <owner/repo> <number>" >&2; exit 2; }
state=$(timeout 20 gh pr view "$2" --repo "$1" --json state --jq .state 2>/dev/null) || { echo "pr-merged: gh pr view failed for $1#$2" >&2; exit 2; }
[ "$state" = MERGED ]
