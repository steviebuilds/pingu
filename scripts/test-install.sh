#!/usr/bin/env bash
# Tests scripts/lib/paths.sh (how ENGINE and DATA are found, including from a symlink in the data dir with no environment),
# the symlinked bin/pingu-send, and the --dry-run output of install-server.sh and install-timers.sh for Linux and macOS.
# Touches only a temp dir. Exits non-zero if any assertion fails.
# Usage: scripts/test-install.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ENGINE_REAL="$(cd "$HERE/.." && pwd -P)"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
fails=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /'; fails=$((fails + 1)); }
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi; }
contains() { if printf '%s\n' "$2" | grep -qF -- "$3"; then pass "$1"; else fail "$1 (missing: $3)" "$2"; fi; }
lacks() { if printf '%s\n' "$2" | grep -qF -- "$3"; then fail "$1 (found: $3)" "$2"; else pass "$1"; fi; }

echo "== paths.sh =="
ENG="$ROOT/engine"; mkdir -p "$ENG/scripts/lib" "$ENG/bin"
cp "$HERE/lib/paths.sh" "$ENG/scripts/lib/paths.sh"
cat > "$ENG/bin/probe" <<'P'
#!/usr/bin/env bash
. "$(dirname "$(readlink -f "$0")")/../scripts/lib/paths.sh"
echo "engine=$PINGU_ENGINE data=$PINGU_DATA export=$PINGU_DATA_DIR"
P
chmod +x "$ENG/bin/probe"
D1="$ROOT/data-one"; mkdir -p "$D1/bin"; printf 'PINGU_OWNER_NAME=Alex\n' > "$D1/pingu.env"
D2="$ROOT/data-two"; mkdir -p "$D2"
HOME_X="$ROOT/home"; mkdir -p "$HOME_X"
probe() { env -i HOME="$HOME_X" PATH="$PATH" "$@"; }

same "PINGU_DATA_DIR wins" "engine=$ENG data=$D2 export=$D2" "$(probe PINGU_DATA_DIR="$D2" PINGU_CREW_DIR="$D1" "$ENG/bin/probe")"
same "PINGU_CREW_DIR is the second choice" "engine=$ENG data=$D1 export=$D1" "$(probe PINGU_CREW_DIR="$D1" "$ENG/bin/probe")"
same "with neither, ~/.pingu" "engine=$ENG data=$HOME_X/.pingu export=$HOME_X/.pingu" "$(probe "$ENG/bin/probe")"

ln -s "$ENG/bin/probe" "$D1/bin/probe"
same "rule 3: a symlink in DATA/bin finds DATA with no environment" "engine=$ENG data=$D1 export=$D1" "$(probe "$D1/bin/probe")"
ln -s "$D1" "$ROOT/data-link"
same "rule 3: DATA is realpath'd" "engine=$ENG data=$D1 export=$D1" "$(probe "$ROOT/data-link/bin/probe")"
mkdir -p "$D2/bin"; ln -s "$ENG/bin/probe" "$D2/bin/probe"
same "rule 3 needs a pingu.env: without one, ~/.pingu" "engine=$ENG data=$HOME_X/.pingu export=$HOME_X/.pingu" "$(probe "$D2/bin/probe")"
printf 'PINGU_OWNER_NAME=Alex\n' > "$D2/crew.env"
same "rule 3 accepts crew.env" "engine=$ENG data=$D2 export=$D2" "$(probe "$D2/bin/probe")"
same "the environment still beats the invoking path" "engine=$ENG data=$ROOT/elsewhere export=$ROOT/elsewhere" "$(probe PINGU_DATA_DIR="$ROOT/elsewhere" "$D1/bin/probe")"

echo "== pingu_load_env =="
printf 'PINGU_OWNER_NAME=FromFile\nPINGU_HOST_NAME=file-host\n' > "$D1/pingu.env"
same "the environment wins over pingu.env, the file fills the rest" "FromEnv file-host" "$(PINGU_DATA_DIR="$D1" probe PINGU_DATA_DIR="$D1" PINGU_OWNER_NAME=FromEnv bash -c '. "$1"; pingu_load_env; echo "$PINGU_OWNER_NAME $PINGU_HOST_NAME"' x "$ENG/scripts/lib/paths.sh")"

echo "== bin/pingu-send through a symlink in DATA/bin =="
ln -s "$ENGINE_REAL/bin/pingu-send" "$D1/bin/pingu-send"
out=$(probe "$D1/bin/pingu-send" 2>&1); code=$?
same "the symlink runs and prints usage (exit 2)" "2" "$code"
contains "usage names the tool" "$out" "usage: pingu-send"

echo "== install-server.sh --dry-run =="
H="$ROOT/home2"; mkdir -p "$H"
printf 'PINGU_OWNER_NAME=Alex\nPINGU_HOST_NAME=pingu-box\nPINGU_BUNDLE_PREFIX=com.example\n' > "$D1/pingu.env"
out=$(HOME="$H" PINGU_DATA_DIR="$D1" PINGU_INSTALL_OS=Linux bash "$HERE/install-server.sh" --dry-run 2>&1); code=$?
same "linux: exit 0" "0" "$code"
contains "linux: unit path" "$out" "would write $H/.config/systemd/user/pingu-server.service"
contains "linux: working directory is DATA" "$out" "WorkingDirectory=$D1"
contains "linux: PINGU_DATA_DIR set" "$out" "Environment=PINGU_DATA_DIR=$D1"
contains "linux: PATH starts with DATA/bin then ENGINE/bin" "$out" "Environment=PATH=$D1/bin:$ENGINE_REAL/bin:"
contains "linux: runs the engine's server" "$out" "$ENGINE_REAL/server/index.mjs"
contains "linux: daemon-reload only" "$out" "would run: systemctl --user daemon-reload"
lacks "linux: no enable without --enable" "$out" "enable --now"
[ ! -e "$H/.config/systemd/user/pingu-server.service" ] && pass "linux: nothing written" || fail "linux: dry run wrote the unit"
out=$(HOME="$H" PINGU_DATA_DIR="$D1" PINGU_INSTALL_OS=Linux bash "$HERE/install-server.sh" --dry-run --enable 2>&1)
contains "linux: --enable adds enable --now" "$out" "would run: systemctl --user enable --now pingu-server.service"
out=$(HOME="$H" PINGU_DATA_DIR="$D1" PINGU_INSTALL_OS=Darwin bash "$HERE/install-server.sh" --print 2>&1); code=$?
same "macos: --print exit 0" "0" "$code"
contains "macos: label uses the bundle prefix" "$out" "<string>com.example.pingu-server</string>"
contains "macos: data dir in the environment" "$out" "$D1"
lacks "macos: no unreplaced placeholder" "$out" "@@"
printf '%s\n' "$out" > "$ROOT/server.plist"

echo "== install-timers.sh --dry-run =="
cp "$ENGINE_REAL/examples/instance/schedules.json" "$ENGINE_REAL/examples/instance/bots.json" "$D1/"
printf 'PINGU_OWNER_NAME=Alex\nPINGU_TZ=Europe/London\n' > "$D1/pingu.env"
UD="$H/.config/systemd/user"; mkdir -p "$UD"
printf '[Unit]\nDescription=Crew: Heartbeat\n' > "$UD/crew-heartbeat.service"; printf '[Unit]\nDescription=Crew: Heartbeat (hourly)\n' > "$UD/crew-heartbeat.timer"
out=$(HOME="$H" PINGU_DATA_DIR="$D1" PINGU_INSTALL_OS=Linux bash "$HERE/install-timers.sh" --dry-run 2>&1); code=$?
same "linux: exit 0" "0" "$code"
contains "linux: pingu-heartbeat.service" "$out" "would write $UD/pingu-heartbeat.service"
contains "linux: pingu-heartbeat.timer" "$out" "would write $UD/pingu-heartbeat.timer"
contains "linux: hourly" "$out" "OnCalendar=hourly"
contains "linux: owner zone on a Day HH:MM routine" "$out" "OnCalendar=Mon..Fri 07:30 Europe/London"
contains "linux: heartbeat is any-zone" "$out" "Description=Pingu: Heartbeat (hourly)"
contains "linux: script runs from ENGINE" "$out" "ExecStart=$ENGINE_REAL/scripts/heartbeat.sh"
contains "linux: prompt routines go through run-scheduled.sh" "$out" "ExecStart=$ENGINE_REAL/scripts/run-scheduled.sh brief"
contains "linux: legacy crew unit is removed" "$out" "would remove $UD/crew-heartbeat.timer"
lacks "linux: no crew- unit written" "$out" "would write $UD/crew-"
[ -e "$UD/crew-heartbeat.timer" ] && pass "linux: the legacy unit is still there after a dry run" || fail "linux: dry run removed the legacy unit"
out=$(HOME="$H" PINGU_DATA_DIR="$D1" PINGU_INSTALL_OS=Linux PINGU_UNIT_PREFIX=acme bash "$HERE/install-timers.sh" --dry-run 2>&1)
contains "linux: PINGU_UNIT_PREFIX renames the units" "$out" "would write $UD/acme-heartbeat.timer"
out=$(HOME="$H" PINGU_DATA_DIR="$D1" PINGU_INSTALL_OS=Darwin PINGU_LAUNCHD_DIR="$H/LaunchAgents" bash "$HERE/install-timers.sh" --dry-run 2>&1); code=$?
same "macos: exit 0" "0" "$code"
contains "macos: a launchd agent per routine" "$out" "$H/LaunchAgents/"
contains "macos: plist body" "$out" "<key>StartCalendarInterval</key>"
printf '%s\n' "$out" > "$ROOT/timers.out"
D3="$ROOT/data-three"; mkdir -p "$D3"
printf '{"x":{"name":"X","bot":"chief-of-staff","prompt":"hi","when":"OnCalendar=weekly"}}\n' > "$D3/schedules.json"; printf 'PINGU_TZ=UTC\n' > "$D3/pingu.env"
out=$(HOME="$H" PINGU_DATA_DIR="$D3" PINGU_INSTALL_OS=Darwin PINGU_LAUNCHD_DIR="$H/LA3" bash "$HERE/install-timers.sh" --dry-run 2>&1); code=$?
[ "$code" != 0 ] && pass "macos: an unsupported when fails loudly (exit $code)" || fail "macos: unsupported when accepted" "$out"
contains "macos: the error names the routine and the form" "$out" "routine x: when 'OnCalendar=weekly' is not supported on macOS"
lacks "macos: nothing is written for it" "$out" "would write"

echo
[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
