#!/usr/bin/env bash
# Writes the user timers for Pingu's routines from DATA/schedules.json, in the owner's current time zone (PINGU_TZ in
# pingu.env, else UTC), and loads them: systemd user timers on Linux, launchd agents on macOS. The heartbeat reruns this when
# the owner moves. Prompt routines start a thread for their bot (run-scheduled.sh); script routines run the script, found in
# DATA first, then ENGINE. Every routine reaches the owner through the lead bot: only the lead bot talks to them.
#   install-timers.sh [--dry-run]    --dry-run prints every file it would write or remove and the commands it would run
# Linux units are named <prefix>-<id> (prefix: PINGU_UNIT_PREFIX, default "pingu"). Legacy crew-<id> units written by an earlier
# version of this script are disabled and removed. macOS agents are <PINGU_BUNDLE_PREFIX or "local">.<prefix>-<id> and support the
# "when" forms hourly, HH:MM, <Day> HH:MM, <Day>..<Day> HH:MM and *:0/N; anything else is refused (systemd takes any OnCalendar form).
# Not available on launchd: randomDelaySec and timeoutSec are ignored there. Overridable: PINGU_SYSTEMD_USER_DIR, PINGU_LAUNCHD_DIR,
# PINGU_INSTALL_OS (Linux or Darwin).
set -euo pipefail
. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
pingu_load_env

DRY=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "install-timers.sh: unknown option $arg" >&2; exit 2 ;;
  esac
done

OS="${PINGU_INSTALL_OS:-$(uname -s)}"
TZ_NAME="${PINGU_TZ:-UTC}"
PREFIX="${PINGU_UNIT_PREFIX:-pingu}"
SCHEDULES="$PINGU_DATA/schedules.json"
[ -f "$SCHEDULES" ] || { echo "install-timers: no $SCHEDULES" >&2; exit 1; }
UNIT_PATH="$PINGU_DATA/bin:$PINGU_ENGINE/bin:$HOME/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
[ "$OS" != Darwin ] || UNIT_PATH="$PINGU_DATA/bin:$PINGU_ENGINE/bin:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

ids=$(jq -r 'to_entries[] | select(.key | test("^[a-z0-9-]+$")) | .key' "$SCHEDULES")
field() { jq -r --arg id "$1" --arg f "$2" '.[$id][$f] // empty' "$SCHEDULES"; }

resolve_script() {
  if [ -x "$PINGU_DATA/$1" ] && [ -f "$PINGU_DATA/$1" ]; then printf '%s\n' "$PINGU_DATA/$1"
  elif [ -x "$PINGU_ENGINE/$1" ] && [ -f "$PINGU_ENGINE/$1" ]; then printf '%s\n' "$PINGU_ENGINE/$1"
  else return 1; fi
}

for id in $ids; do
  [ "$id" != server ] || { echo "install-timers: routine id 'server' is reserved (pingu-server.service is the server)" >&2; exit 1; }
  [ -n "$(field "$id" when)" ] || { echo "install-timers: routine $id has no 'when'" >&2; exit 1; }
  script=$(field "$id" script)
  if [ -n "$script" ] && ! resolve_script "$script" > /dev/null; then
    echo "install-timers: routine $id: script $script is not an executable file in $PINGU_DATA or $PINGU_ENGINE" >&2; exit 1
  fi
done

say() { printf '%s\n' "$*"; }
write_file() {
  local path="$1" content="$2"
  if [ "$DRY" = 1 ]; then say "dry-run: would write $path:"; printf '%s\n' "$content"; return 0; fi
  mkdir -p "$(dirname "$path")"
  printf '%s\n' "$content" > "$path"
}
remove_file() {
  if [ "$DRY" = 1 ]; then say "dry-run: would remove $1"; else rm -f "$1"; fi
}
run() {
  if [ "$DRY" = 1 ]; then say "dry-run: would run: $*"; else "$@" > /dev/null 2>&1 || true; fi
}

exec_for() {
  local id="$1" script
  script=$(field "$id" script)
  if [ -n "$script" ]; then resolve_script "$script"; else printf '%s\n' "$PINGU_ENGINE/scripts/run-scheduled.sh $id"; fi
}

install_systemd() {
  local UNITS="${PINGU_SYSTEMD_USER_DIR:-$HOME/.config/systemd/user}" id name when script zone exec_start extra delay legacy f
  shopt -s nullglob
  if [ "$PREFIX" != crew ]; then
    for f in "$UNITS"/crew-*.service; do
      grep -Eq '^Description=Crew: |^ExecStart=.*/(run-scheduled|heartbeat)\.sh' "$f" || continue
      legacy=$(basename "$f" .service)
      run systemctl --user disable --now "$legacy.timer"
      remove_file "$UNITS/$legacy.timer"; remove_file "$f"
    done
  fi
  for id in $ids; do
    name=$(field "$id" name); when=$(field "$id" when); script=$(field "$id" script)
    zone=" $TZ_NAME"; [ "$(field "$id" anyZone)" = true ] && zone=""
    exec_start=$(exec_for "$id")
    extra=""; [ -z "$script" ] || extra="
Nice=10"
    write_file "$UNITS/$PREFIX-$id.service" "[Unit]
Description=Pingu: $name

[Service]
Type=oneshot
WorkingDirectory=$PINGU_DATA
Environment=PINGU_DATA_DIR=$PINGU_DATA
Environment=PATH=$UNIT_PATH
ExecStart=$exec_start
TimeoutStartSec=$(field "$id" timeoutSec | grep . || echo 120)$extra"
    delay=$(field "$id" randomDelaySec)
    [ -z "$delay" ] || delay="
RandomizedDelaySec=$delay"
    write_file "$UNITS/$PREFIX-$id.timer" "[Unit]
Description=Pingu: $name ($when$zone)

[Timer]
OnCalendar=$when$zone$delay
Persistent=true

[Install]
WantedBy=timers.target"
  done
  for f in "$UNITS"/"$PREFIX"-*.timer; do
    id=$(basename "$f" .timer); id=${id#"$PREFIX"-}
    printf '%s\n' $ids | grep -qxF "$id" && continue
    run systemctl --user disable --now "$PREFIX-$id.timer"
    remove_file "$UNITS/$PREFIX-$id.timer"; remove_file "$UNITS/$PREFIX-$id.service"
  done
  if [ "$DRY" = 1 ]; then
    say "dry-run: would run: systemctl --user daemon-reload"
    # shellcheck disable=SC2046
    [ -z "$ids" ] || say "dry-run: would run: systemctl --user enable --now $(printf "$PREFIX-%s.timer " $ids)"
    return 0
  fi
  systemctl --user daemon-reload
  # shellcheck disable=SC2046
  [ -z "$ids" ] || systemctl --user enable --now $(printf "$PREFIX-%s.timer " $ids) > /dev/null
}

DAYNUM=(Sun Mon Tue Wed Thu Fri Sat)
day_index() { local i; for i in 0 1 2 3 4 5 6; do [ "${DAYNUM[$i]}" = "$1" ] && { echo "$i"; return 0; }; done; return 1; }

calendar_entries() {
  local id="$1" when="$2" zoned="$3" a b h m wd step first last d line epoch
  case "$when" in
    hourly) echo "* * 0"; return ;;
    "*:0/"*)
      step="${when#*:0/}"
      [[ "$step" =~ ^[0-9]+$ ]] && [ "$step" -ge 1 ] && [ "$step" -le 59 ] && [ $((60 % step)) = 0 ] \
        || { echo "install-timers: routine $id: '$when' is not supported on macOS (steps must divide 60)" >&2; exit 1; }
      for ((m = 0; m < 60; m += step)); do echo "* * $m"; done
      return ;;
  esac
  if [[ "$when" =~ ^([0-9]{2}):([0-9]{2})$ ]]; then
    wd=""; h="${BASH_REMATCH[1]}"; m="${BASH_REMATCH[2]}"
  elif [[ "$when" =~ ^([A-Z][a-z]{2})(\.\.([A-Z][a-z]{2}))?\ ([0-9]{2}):([0-9]{2})$ ]]; then
    a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[3]}"; h="${BASH_REMATCH[4]}"; m="${BASH_REMATCH[5]}"
    first=$(day_index "$a") || { echo "install-timers: routine $id: unknown day in '$when'" >&2; exit 1; }
    if [ -n "$b" ]; then last=$(day_index "$b") || { echo "install-timers: routine $id: unknown day in '$when'" >&2; exit 1; }; else last=$first; fi
    [ "$first" -le "$last" ] || { echo "install-timers: routine $id: '$when' wraps past Saturday, which is not supported on macOS" >&2; exit 1; }
    wd=""; for ((d = first; d <= last; d++)); do wd="$wd $d"; done
  else
    echo "install-timers: routine $id: when '$when' is not supported on macOS (use hourly, HH:MM, Day HH:MM, Day..Day HH:MM or *:0/N)" >&2; exit 1
  fi
  h=$((10#$h)); m=$((10#$m))
  if [ -z "$wd" ]; then
    if [ "$zoned" = 1 ]; then
      epoch=$(TZ="$TZ_NAME" date -d "$(printf '%02d:%02d' "$h" "$m")" +%s)
      line=$(env -u TZ date -d "@$epoch" '+%H %M'); echo "* $((10#${line% *})) $((10#${line#* }))"
    else echo "* $h $m"; fi
    return
  fi
  for d in $wd; do
    if [ "$zoned" = 1 ]; then
      epoch=$(TZ="$TZ_NAME" date -d "${DAYNUM[$d]} $(printf '%02d:%02d' "$h" "$m")" +%s)
      line=$(env -u TZ date -d "@$epoch" '+%w %H %M')
      set -- $line; echo "$1 $((10#$2)) $((10#$3))"
    else echo "$d $h $m"; fi
  done
}

plist_for() {
  local id="$1" label="$2" when script zoned exec_start entries wd h m logdir
  when=$(field "$id" when); script=$(field "$id" script)
  zoned=1; [ "$(field "$id" anyZone)" = true ] && zoned=0
  entries=$(calendar_entries "$id" "$when" "$zoned")
  logdir="$PINGU_DATA/state/launchd"
  exec_start=$(exec_for "$id")
  local args="" w
  for w in $exec_start; do args="$args
    <string>$w</string>"; done
  printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' '<plist version="1.0">' '<dict>'
  printf '  <key>Label</key>\n  <string>%s</string>\n' "$label"
  printf '  <key>WorkingDirectory</key>\n  <string>%s</string>\n' "$PINGU_DATA"
  printf '  <key>ProgramArguments</key>\n  <array>%s\n  </array>\n' "$args"
  printf '  <key>EnvironmentVariables</key>\n  <dict>\n    <key>PINGU_DATA_DIR</key>\n    <string>%s</string>\n    <key>PATH</key>\n    <string>%s</string>\n  </dict>\n' "$PINGU_DATA" "$UNIT_PATH"
  [ -z "$script" ] || printf '  <key>Nice</key>\n  <integer>10</integer>\n'
  printf '  <key>StartCalendarInterval</key>\n  <array>\n'
  while read -r wd h m; do
    printf '    <dict>\n'
    [ "$wd" = '*' ] || printf '      <key>Weekday</key>\n      <integer>%s</integer>\n' "$wd"
    [ "$h" = '*' ] || printf '      <key>Hour</key>\n      <integer>%s</integer>\n' "$h"
    printf '      <key>Minute</key>\n      <integer>%s</integer>\n    </dict>\n' "$m"
  done <<< "$entries"
  printf '  </array>\n'
  printf '  <key>StandardOutPath</key>\n  <string>%s/%s.log</string>\n  <key>StandardErrorPath</key>\n  <string>%s/%s.log</string>\n' "$logdir" "$id" "$logdir" "$id"
  printf '</dict>\n</plist>\n'
}

install_launchd() {
  local DIR="${PINGU_LAUNCHD_DIR:-$HOME/Library/LaunchAgents}" BUNDLE="${PINGU_BUNDLE_PREFIX:-local}" id label f plist uid
  uid=$(id -u)
  shopt -s nullglob
  for id in $ids; do
    calendar_entries "$id" "$(field "$id" when)" 1 > /dev/null || exit 1
  done
  [ "$DRY" = 1 ] || mkdir -p "$PINGU_DATA/state/launchd"
  for id in $ids; do
    label="$BUNDLE.$PREFIX-$id"
    plist=$(plist_for "$id" "$label")
    if [ "$DRY" = 1 ]; then write_file "$DIR/$label.plist" "${plist%$'\n'}"; continue; fi
    if [ -f "$DIR/$label.plist" ] && [ "$(cat "$DIR/$label.plist")" = "${plist%$'\n'}" ]; then continue; fi
    run launchctl bootout "gui/$uid/$label"
    write_file "$DIR/$label.plist" "${plist%$'\n'}"
    run launchctl bootstrap "gui/$uid" "$DIR/$label.plist"
  done
  for f in "$DIR/$BUNDLE.$PREFIX-"*.plist; do
    label=$(basename "$f" .plist); id=${label#"$BUNDLE.$PREFIX-"}
    printf '%s\n' $ids | grep -qxF "$id" && continue
    run launchctl bootout "gui/$uid/$label"
    remove_file "$f"
  done
}

case "$OS" in
  Linux) install_systemd ;;
  Darwin) install_launchd ;;
  *) echo "install-timers: unsupported OS $OS (Linux with systemd or macOS)" >&2; exit 1 ;;
esac
