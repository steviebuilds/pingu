#!/bin/bash
# Run one shell command inside the logged-in GUI session on the build Mac
# (signing keys, screen capture). SSH sessions can't reach either.
# Usage: Tools/gui-run.sh <name> '<shell command>'   Output goes to build/logs/<name>.log
set -euo pipefail
cd "$(dirname "$0")/.."
name="$1"; cmd="$2"
mkdir -p build/logs
log="$PWD/build/logs/$name.log"; status="$PWD/build/logs/$name.status"
rm -f "$log" "$status"
prefix=$(sed -n 's/^PINGU_BUNDLE_PREFIX *= *//p' Config/Local.xcconfig 2>/dev/null | tr -d '[:space:]') || true
label="${prefix:-local}.pingu.run.$name"
plist="/tmp/$label.plist"
script="/tmp/$label.sh"
printf 'cd %q\n( %s ) > %q 2>&1\necho $? > %q\n' "$PWD" "$cmd" "$log" "$status" > "$script"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array><string>/bin/bash</string><string>$script</string></array>
<key>RunAtLoad</key><true/>
<key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST
uid=$(id -u)

# Stop the launchd job and everything it started (xcodebuild, the app under test) and remove the
# temp files. Runs on every exit, including Ctrl-C, SIGTERM and a dropped ssh (SIGHUP), so an
# interrupted caller doesn't leave the job running on the build Mac.
cleaned=
cleanup() {
  [ -n "$cleaned" ] && return 0
  cleaned=1
  trap '' INT TERM HUP
  local pid pgid="" mine
  pid=$(launchctl print "gui/$uid/$label" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }') || true
  if [ -n "$pid" ]; then pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ') || true; fi
  launchctl bootout "gui/$uid/$label" 2>/dev/null || true
  # bootout normally kills the job's process group; make sure, in case something detached from it.
  # Only a group the job leads (its pid is the group id), never ours and never 0 or 1.
  mine=$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ') || true
  if [ -n "$pgid" ] && [ "$pgid" = "$pid" ] && [ "$pgid" -gt 1 ] && [ "$pgid" != "$mine" ]; then
    kill -TERM -- "-$pgid" 2>/dev/null || true
    for _ in 1 2 3 4 5; do kill -0 -- "-$pgid" 2>/dev/null || break; sleep 1; done
    if kill -0 -- "-$pgid" 2>/dev/null; then kill -KILL -- "-$pgid" 2>/dev/null || true; fi
  fi
  rm -f "$plist" "$script"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 129' HUP

launchctl bootout "gui/$uid/$label" 2>/dev/null || true
launchctl bootstrap "gui/$uid" "$plist"
for _ in $(seq 1 1800); do [ -f "$status" ] && break; sleep 1; done
cleanup
[ -f "$status" ] || { echo "timed out; see $log"; exit 124; }
exit "$(cat "$status")"
