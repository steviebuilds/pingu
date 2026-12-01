#!/bin/bash
# Laptop Wi-Fi hook: tells the Pingu host when this laptop joins a different Wi-Fi network, so an event reminder
# (remind-on 'wifi:<network name>*' ...) fires at once instead of being polled.
# Installed on the laptop as ~/.pingu-wifi/wifi-hook.sh by scripts/laptop-wifi/install.sh and run by the launchd agent
# <bundle prefix>.pingu-wifi-hook (scripts/laptop-wifi/wifi-hook.plist.in) on a network change and at load. Plain bash 3.2 (macOS).
#
# external: macOS 27 redacts the connected SSID for an unprivileged user, so the network name is the first entry of
# `networksetup -listpreferredwirelessnetworks en0` (the most recently joined). A network change sends several notifications in
# a row, so the hook waits PINGU_WIFI_SETTLE seconds (default 5) and then reads the state once.
#
# Each run: when Wi-Fi is up (ipconfig getifaddr en0), the fingerprint is the first preferred network's name plus the default
# gateway's MAC. If it differs from wifi-hook.last, run on the host over ssh (PINGU_SSH_HOST)
# `<engine>/scripts/remind-fire.sh "wifi:<name>"` with PINGU_DATA_DIR set (BatchMode, 8 s connect timeout, ServerAlive 5 s x 3, each try killed after
# PINGU_WIFI_ATTEMPT_MAX seconds, default 60; up to 6 tries 10 s apart while the VPN reconnects), and write wifi-hook.last only after it succeeds. The name travels base64-encoded, so spaces and quotes are safe.
# Every run appends one observation line to wifi-hook.log (ISO time, ip, first three preferred names, gateway, its
# MAC, AirPort ProfileID, action), trimmed to the last 500 lines.
# Required (set in the launchd agent by install.sh): PINGU_SSH_HOST, PINGU_REMOTE_ENGINE, PINGU_REMOTE_DATA.
# Overridable for tests: PINGU_WIFI_SETTLE, PINGU_WIFI_RETRIES, PINGU_WIFI_RETRY_SLEEP, PINGU_WIFI_ATTEMPT_MAX, PINGU_WIFI_DIR.
set -u

DIR="${PINGU_WIFI_DIR:-$HOME/.pingu-wifi}"
LOG="$DIR/wifi-hook.log"
LAST="$DIR/wifi-hook.last"
HOST="${PINGU_SSH_HOST:-}"
REMOTE_ENGINE="${PINGU_REMOTE_ENGINE:-}"
REMOTE_DATA="${PINGU_REMOTE_DATA:-}"
[ -n "$HOST" ] && [ -n "$REMOTE_ENGINE" ] && [ -n "$REMOTE_DATA" ] || { echo "wifi-hook: PINGU_SSH_HOST, PINGU_REMOTE_ENGINE and PINGU_REMOTE_DATA must be set" >&2; exit 0; }
RETRIES="${PINGU_WIFI_RETRIES:-6}"
RETRY_SLEEP="${PINGU_WIFI_RETRY_SLEEP:-10}"
ATTEMPT_MAX="${PINGU_WIFI_ATTEMPT_MAX:-60}"
mkdir -p "$DIR" || exit 0

ssh_once() {
  ssh -o BatchMode=yes -o ConnectTimeout=8 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 "$HOST" "$1" > /dev/null 2>&1 &
  local pid=$! killer rc
  ( sleep "$ATTEMPT_MAX"; kill "$pid" 2> /dev/null ) > /dev/null 2>&1 &
  killer=$!
  wait "$pid"
  rc=$?
  kill "$killer" 2> /dev/null
  return $rc
}

sleep "${PINGU_WIFI_SETTLE:-5}"

ip=$(ipconfig getifaddr en0 2>/dev/null)
prefs=$(networksetup -listpreferredwirelessnetworks en0 2>/dev/null | sed -n '2,4p' | sed 's/^[[:space:]]*//')
name=$(printf '%s\n' "$prefs" | sed -n 1p)
gw=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')
mac=""
[ -n "$gw" ] && mac=$(arp -n "$gw" 2>/dev/null | sed -n 's/.* at \([0-9a-f:]*\) .*/\1/p')
profile=$(scutil <<< "show State:/Network/Interface/en0/AirPort" 2>/dev/null | sed -n 's/.*ProfileID : //p')
names=$(printf '%s\n' "$prefs" | paste -sd'|' -)

action=none
if [ -z "$ip" ] || [ -z "$name" ]; then
  action=wifi-down
elif [ "$name|$mac" = "$(cat "$LAST" 2>/dev/null)" ]; then
  action=unchanged
else
  b64=$(printf 'wifi:%s' "$name" | base64 | tr -d '\n')
  action=send-failed
  try=1
  while [ "$try" -le "$RETRIES" ]; do
    if ssh_once "key=\$(printf %s '$b64' | base64 -d); PINGU_DATA_DIR='$REMOTE_DATA' '$REMOTE_ENGINE/scripts/remind-fire.sh' \"\$key\""; then
      printf '%s' "$name|$mac" > "$LAST"
      action=sent
      break
    fi
    [ "$try" -lt "$RETRIES" ] && sleep "$RETRY_SLEEP"
    try=$((try + 1))
  done
fi

printf '%s\tip=%s\tpreferred=%s\tgateway=%s\tmac=%s\tprofile=%s\taction=%s\n' "$(date -u +%FT%TZ)" "${ip:--}" "${names:--}" "${gw:--}" "${mac:--}" "${profile:--}" "$action" >> "$LOG"
if [ -f "$LOG" ] && [ "$(wc -l < "$LOG")" -gt 500 ]; then
  tail -n 500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi
exit 0
