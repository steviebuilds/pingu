#!/usr/bin/env bash
# Installs the Pingu server as a user service for this machine: a systemd user unit on Linux, a launchd agent on macOS.
#   install-server.sh              write the unit (or plist) if it changed; on Linux also daemon-reload
#                                  (does not start or restart the server: use deploy-server.sh to restart it)
#   install-server.sh --enable     as above, then start it now and at login (systemctl enable --now, or launchctl bootstrap)
#   install-server.sh --print      print the rendered unit (or plist) on stdout and change nothing
#   install-server.sh --dry-run    say what would be written and run, and change nothing
# The unit runs ENGINE/server/index.mjs with the data dir as its working directory and PINGU_DATA_DIR set; PATH starts with
# DATA/bin, then ENGINE/bin. Reads pingu.env in the data dir: PINGU_NODE_BIN (default: `command -v node`),
# PINGU_SERVER_PATH_EXTRA (extra colon-separated PATH folders for bot runs, optional) and PINGU_BUNDLE_PREFIX (launchd label prefix,
# default "local"). Overridable: PINGU_SYSTEMD_USER_DIR, PINGU_LAUNCHD_DIR, PINGU_INSTALL_OS (Linux or Darwin).
set -Eeuo pipefail
. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
pingu_load_env

mode=install; enable=0
for arg in "$@"; do
  case "$arg" in
    --print) mode=print ;;
    --dry-run) mode=dry ;;
    --enable) enable=1 ;;
    -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "install-server.sh: unknown option $arg" >&2; exit 2 ;;
  esac
done

OS="${PINGU_INSTALL_OS:-$(uname -s)}"
NODE="${PINGU_NODE_BIN:-$(command -v node || true)}"
[ -n "$NODE" ] || { echo "install-server.sh: node not found; set PINGU_NODE_BIN" >&2; exit 1; }
EXTRA="${PINGU_SERVER_PATH_EXTRA:-}"
[ -z "$EXTRA" ] || EXTRA="${EXTRA%:}:"

case "$OS" in
  Linux)
    TEMPLATE="$PINGU_ENGINE/server/pingu-server.service.in"
    TARGET="${PINGU_SYSTEMD_USER_DIR:-$HOME/.config/systemd/user}/pingu-server.service"
    ;;
  Darwin)
    LABEL="${PINGU_BUNDLE_PREFIX:-local}.pingu-server"
    TEMPLATE="$PINGU_ENGINE/scripts/launchd/pingu-server.plist.in"
    TARGET="${PINGU_LAUNCHD_DIR:-$HOME/Library/LaunchAgents}/$LABEL.plist"
    ;;
  *) echo "install-server.sh: unsupported OS $OS (Linux with systemd or macOS)" >&2; exit 1 ;;
esac
[ -f "$TEMPLATE" ] || { echo "install-server.sh: missing template $TEMPLATE" >&2; exit 1; }

render() {
  local text
  text="$(cat "$TEMPLATE"; echo x)"; text="${text%x}"
  text="${text//@HOME@/"$HOME"}"
  text="${text//@DATA@/"$PINGU_DATA"}"
  text="${text//@ENGINE@/"$PINGU_ENGINE"}"
  text="${text//@NODE@/"$NODE"}"
  text="${text//@PATH_EXTRA@/"$EXTRA"}"
  text="${text//@LABEL@/"${LABEL:-}"}"
  printf '%s' "$text"
}

if [ "$mode" = print ]; then render; exit 0; fi

if [ "$mode" = dry ]; then
  echo "dry-run: would write $TARGET:"
  render
  if [ "$OS" = Linux ]; then
    echo "dry-run: would run: systemctl --user daemon-reload"
    [ "$enable" = 0 ] || echo "dry-run: would run: systemctl --user enable --now pingu-server.service"
  else
    echo "dry-run: would create $PINGU_DATA/state/pingu for the server log"
    [ "$enable" = 0 ] || echo "dry-run: would run: launchctl bootstrap gui/$(id -u) $TARGET"
  fi
  exit 0
fi

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
render > "$tmp"
changed=1
if cmp -s "$tmp" "$TARGET"; then changed=0; echo "$(basename "$TARGET") is up to date"; fi
if [ "$changed" = 1 ]; then
  install -D -m 644 "$tmp" "$TARGET"
  if [ "$OS" = Linux ]; then
    systemctl --user daemon-reload
    echo "$(basename "$TARGET") installed at $TARGET (not restarted)"
  else
    mkdir -p "$PINGU_DATA/state/pingu"
    echo "$(basename "$TARGET") installed at $TARGET (not restarted)"
  fi
fi
if [ "$enable" = 1 ]; then
  if [ "$OS" = Linux ]; then
    systemctl --user enable --now pingu-server.service
  else
    mkdir -p "$PINGU_DATA/state/pingu"
    launchctl bootstrap "gui/$(id -u)" "$TARGET"
  fi
fi
