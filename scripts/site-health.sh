#!/usr/bin/env bash
# Production sites (customer check, scripts/customer-checks.sh). Model-free; prints
# "BROKEN: <host> down: ..." for each URL that answers 5xx or not at all, nothing when all are up.
# A first failure is retried once, allowing 90 s, so a slow cold start or one dropped connection isn't an outage. URLs are checked in parallel.
# Env: HEALTH_URLS (space-separated; else heartbeat.json "healthUrls", an array; HEARTBEAT_CONFIG points at
# another file), HEALTH_RETRY_SLEEP (seconds before the retry, default 10). No URLs configured: nothing to check.
set -uo pipefail
. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
HB_CONFIG="${HEARTBEAT_CONFIG:-$PINGU_DATA/heartbeat.json}"
if [ -z "${HEALTH_URLS:-}" ]; then
  HEALTH_URLS=""
  [ -f "$HB_CONFIG" ] && HEALTH_URLS=$(jq -r '(.healthUrls // [])[]? | strings' "$HB_CONFIG" 2>/dev/null | tr '\n' ' ')
fi
URLS="$HEALTH_URLS"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
i=0
for url in $URLS; do
  i=$((i + 1))
  (
    code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "$url")
    if [ "$code" = 000 ] || [ "$code" -ge 500 ]; then
      first=$code
      sleep "${HEALTH_RETRY_SLEEP:-10}"
      code=$(curl -s -o /dev/null -m 90 -w '%{http_code}' "$url")
      if [ "$code" = 000 ] || [ "$code" -ge 500 ]; then
        host=${url#*://}; host=${host%%/*}
        echo "BROKEN: $host down: $url answered HTTP $code (HTTP $first on the first try; 000 means no answer)." > "$tmp/$i"
      fi
    fi
  ) &
done
wait
cat "$tmp"/* 2>/dev/null
exit 0
