#!/usr/bin/env bash
# Installs the laptop Wi-Fi hook, run from the Pingu host: copies scripts/laptop-wifi/wifi-hook.sh to ~/.pingu-wifi/wifi-hook.sh
# on the laptop and the launchd agent rendered from wifi-hook.plist.in to ~/Library/LaunchAgents, then reloads it:
# launchctl bootout (a failure is ignored) and launchctl bootstrap gui/<uid>. Prints the agent's status.
# Safe to run again. The agent label is ${PINGU_BUNDLE_PREFIX:-local}.pingu-wifi-hook. Remove with:
#   ssh <laptop> 'launchctl bootout gui/$(id -u)/<label>; rm -r ~/Library/LaunchAgents/<label>.plist ~/.pingu-wifi'
#
# Usage: install.sh [--dry-run]
#   --dry-run prints the rendered agent plist and the steps; connects to nothing.
# Config (env or pingu.env):
#   PINGU_LAPTOP_HOST   ssh alias of the laptop, as the host reaches it (required)
#   PINGU_SSH_HOST      ssh alias of the host, as the laptop reaches it (required; the hook connects back with it)
#   PINGU_BUNDLE_PREFIX reverse-DNS prefix for the launchd label (default local)
#   PINGU_WIFI_DIR      hook directory on the laptop, relative to its home when not absolute (default .pingu-wifi)
set -uo pipefail

. "$(dirname "$(readlink -f "$0")")/../lib/paths.sh"
pingu_load_env

DRY=0
case "${1:-}" in
  --dry-run) DRY=1 ;;
  -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
  "") ;;
  *) echo "install.sh: unknown option $1" >&2; exit 2 ;;
esac

HERE="$PINGU_ENGINE/scripts/laptop-wifi"
PREFIX="${PINGU_BUNDLE_PREFIX:-local}"
LABEL="$PREFIX.pingu-wifi-hook"
LAPTOP="${PINGU_LAPTOP_HOST:-${PINGU_TZ_SOURCE_HOST:-}}"
HOST_ALIAS="${PINGU_SSH_HOST:-}"
WIFI_DIR_NAME="${PINGU_WIFI_DIR:-.pingu-wifi}"
[ -n "$HOST_ALIAS" ] || { echo "install.sh: set PINGU_SSH_HOST to the host's ssh alias as the laptop reaches it" >&2; exit 2; }
[ "$DRY" = 1 ] || [ -n "$LAPTOP" ] || { echo "install.sh: set PINGU_LAPTOP_HOST to the laptop's ssh alias" >&2; exit 2; }
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=8 "$LAPTOP")

render() {
  local home=$1 dir=$2 plist
  plist=$(cat "$HERE/wifi-hook.plist.in")
  plist=${plist//@LABEL@/$LABEL}
  plist=${plist//@HOOK@/$dir/wifi-hook.sh}
  plist=${plist//@WIFI_DIR@/$dir}
  plist=${plist//@SSH_HOST@/$HOST_ALIAS}
  plist=${plist//@REMOTE_ENGINE@/$PINGU_ENGINE}
  plist=${plist//@REMOTE_DATA@/$PINGU_DATA}
  printf '%s\n' "$plist"
}

if [ "$DRY" = 1 ]; then
  echo "would copy $HERE/wifi-hook.sh to <laptop home>/$WIFI_DIR_NAME/wifi-hook.sh"
  echo "would write ~/Library/LaunchAgents/$LABEL.plist:"
  render '<home>' "<home>/$WIFI_DIR_NAME"
  echo "would run: plutil -lint, launchctl bootout, launchctl bootstrap gui/<uid>"
  exit 0
fi

laptop_home=$("${SSH[@]}" 'printf %s "$HOME"') || { echo "install.sh: can't reach $LAPTOP over ssh" >&2; exit 1; }
[ -n "$laptop_home" ] || { echo "install.sh: $LAPTOP gave no home directory" >&2; exit 1; }
case "$WIFI_DIR_NAME" in /*) dir=$WIFI_DIR_NAME ;; *) dir="$laptop_home/$WIFI_DIR_NAME" ;; esac

"${SSH[@]}" "mkdir -p '$dir' ~/Library/LaunchAgents" || exit 1
"${SSH[@]}" "cat > '$dir/wifi-hook.sh' && chmod 755 '$dir/wifi-hook.sh'" < "$HERE/wifi-hook.sh" || exit 1
render "$laptop_home" "$dir" | "${SSH[@]}" "cat > ~/Library/LaunchAgents/$LABEL.plist" || exit 1

"${SSH[@]}" "plutil -lint ~/Library/LaunchAgents/$LABEL.plist" || exit 1
"${SSH[@]}" "launchctl bootout gui/\$(id -u)/$LABEL 2>/dev/null; launchctl bootstrap gui/\$(id -u) ~/Library/LaunchAgents/$LABEL.plist" || { echo "install.sh: launchctl bootstrap failed" >&2; exit 1; }
"${SSH[@]}" "launchctl print gui/\$(id -u)/$LABEL | grep -E 'state =|path =|runs =|last exit code|run interval|event triggers' | head -n 12"
echo "Installed. The hook has run once at load; see $dir/wifi-hook.log on $LAPTOP."
