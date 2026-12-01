#!/usr/bin/env bash
# Read-only check for scripts/remind-check.sh (remind-on --check): a URL answers with success, and optionally its body contains a string.
# For "the deploy is healthy".
#
# Usage: url-ok.sh <url> [substring]
# Exit 0 = curl -fsS -m 10 succeeds (and the body contains the substring, if given); 1 = not; 2 = bad usage.
set -uo pipefail

{ [ $# -ge 1 ] && [ $# -le 2 ] && [[ "$1" == http://* || "$1" == https://* ]]; } || { echo "usage: url-ok.sh <http(s)-url> [substring]" >&2; exit 2; }
body=$(curl -fsS -m 10 -- "$1" 2>/dev/null) || exit 1
[ $# -eq 1 ] || grep -qF -- "$2" <<< "$body"
