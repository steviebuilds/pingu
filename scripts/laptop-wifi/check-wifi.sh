#!/usr/bin/env bash
# Read-only check for scripts/remind-check.sh (remind-on --check): the laptop is on a Wi-Fi network whose name contains a substring.
#
# Usage: check-wifi.sh <name-substring>
# Exit 0 = Wi-Fi is up and the first preferred network contains the substring (case-insensitive); 1 = not; 2 = bad usage
# or the laptop can't be reached (ssh, BatchMode, 8 s connect timeout).
#
# external: macOS 27 redacts the connected SSID everywhere an unprivileged user can read it (ipconfig getsummary,
# system_profiler SPAirPortDataType, scutil AirPort, networksetup -getairportnetwork, log show); the known-networks
# plist and DHCP leases are root-only. What stays readable is the preferred-network list, which macOS orders
# most-recently-joined first, so the first entry stands in for the current network.
# Each run appends one observation to state/checks/wifi.log (override PINGU_WIFI_LOG): ISO time, the first three
# preferred names, the default gateway IP and its MAC, the AirPort ProfileID.
# Config: PINGU_LAPTOP_HOST (ssh alias of the laptop; required), PINGU_WIFI_LOG.
set -uo pipefail

[ $# -eq 1 ] && [ -n "$1" ] || { echo "usage: check-wifi.sh <name-substring>" >&2; exit 2; }
needle="$1"
. "$(dirname "$(readlink -f "$0")")/../lib/paths.sh"
pingu_load_env
LOG="${PINGU_WIFI_LOG:-$PINGU_DATA/state/checks/wifi.log}"
HOST="${PINGU_LAPTOP_HOST:-${PINGU_TZ_SOURCE_HOST:-}}"
[ -n "$HOST" ] || { echo "check-wifi: set PINGU_LAPTOP_HOST to the laptop's ssh alias" >&2; exit 2; }

remote='ip=$(ipconfig getifaddr en0 2>/dev/null)
echo "ip=$ip"
networksetup -listpreferredwirelessnetworks en0 2>/dev/null | sed -n "2,4p" | sed "s/^[[:space:]]*/pref=/"
gw=$(route -n get default 2>/dev/null | awk "/gateway:/{print \$2}")
echo "gw=$gw"
[ -n "$gw" ] && echo "mac=$(arp -n "$gw" 2>/dev/null | sed -n "s/.* at \([0-9a-f:]*\) .*/\1/p")"
echo "profile=$(scutil <<< "show State:/Network/Interface/en0/AirPort" 2>/dev/null | sed -n "s/.*ProfileID : //p")"'

out=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" "$remote") || { echo "check-wifi: can't read from $HOST over ssh" >&2; exit 2; }

ip=$(sed -n 's/^ip=//p' <<< "$out")
first=$(sed -n 's/^pref=//p' <<< "$out" | sed -n 1p)
names=$(sed -n 's/^pref=//p' <<< "$out" | paste -sd'|' -)
gw=$(sed -n 's/^gw=//p' <<< "$out")
mac=$(sed -n 's/^mac=//p' <<< "$out")
profile=$(sed -n 's/^profile=//p' <<< "$out")

mkdir -p "$(dirname "$LOG")" 2>/dev/null \
  && printf '%s\tip=%s\tpreferred=%s\tgateway=%s\tmac=%s\tprofile=%s\n' "$(date -u +%FT%TZ)" "${ip:--}" "${names:--}" "${gw:--}" "${mac:--}" "${profile:--}" >> "$LOG"

[ -n "$ip" ] || exit 1
case "${first,,}" in *"${needle,,}"*) exit 0 ;; esac
exit 1
