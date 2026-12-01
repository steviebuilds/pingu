#!/usr/bin/env bash
# End-to-end tests for bin/pingu: help, version, paths, init (dry run, real, refusal, merge, custom lead bot, full install with a fake
# systemctl and a fake health endpoint), doctor (passing and each failure) and search. Touches only a temp dir.
# Usage: scripts/test-pingu-cli.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ENGINE="$(cd "$HERE/.." && pwd -P)"
PINGU="$ENGINE/bin/pingu"
ROOT="$(mktemp -d)"
PIDFILE="$ROOT/health.pid"
cleanup() { [ -f "$PIDFILE" ] && kill "$(cat "$PIDFILE")" 2>/dev/null; rm -rf "$ROOT"; }
trap cleanup EXIT
fails=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /'; fails=$((fails + 1)); }
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi; }
contains() { if printf '%s\n' "$2" | grep -qF -- "$3"; then pass "$1"; else fail "$1 (missing: $3)" "$2"; fi; }
lacks() { if printf '%s\n' "$2" | grep -qF -- "$3"; then fail "$1 (found: $3)" "$2"; else pass "$1"; fi; }
exists() { if [ -e "$2" ]; then pass "$1"; else fail "$1 ($2 is missing)"; fi; }
absent() { if [ -e "$2" ]; then fail "$1 ($2 exists)"; else pass "$1"; fi; }
mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

HOME_X="$ROOT/home"
FAKEBIN="$ROOT/bin"
mkdir -p "$HOME_X/.claude" "$FAKEBIN"
echo '{}' > "$HOME_X/.claude/.credentials.json"
printf '#!/bin/sh\nexit 0\n' > "$FAKEBIN/claude"
printf '#!/bin/sh\nexit 0\n' > "$FAKEBIN/tailscale"
cat > "$FAKEBIN/systemctl" <<SC
#!/bin/sh
echo "\$*" >> "$ROOT/systemctl.log"
case "\$2" in
  is-active) echo active ;;
esac
exit 0
SC
chmod +x "$FAKEBIN/claude" "$FAKEBIN/tailscale" "$FAKEBIN/systemctl"

pingu() {
  env -i HOME="$HOME_X" PATH="$FAKEBIN:$PATH" PINGU_OWNER_NAME=Alex PINGU_TZ=Europe/London PINGU_CITY=London \
    PINGU_ALLOWED_LOGINS=alex@example.com PINGU_HOST_NAME=pingu-box PINGU_INSTALL_OS=Linux \
    PINGU_SYSTEMD_USER_DIR="$ROOT/units" "$@"
}

echo "== help, version, errors =="
out=$(pingu "$PINGU" help 2>&1); code=$?
same "help exits 0" "0" "$code"
for word in init doctor search paths version; do contains "help lists $word" "$out" "  $word "; done
same "no arguments prints help too" "$out" "$(pingu "$PINGU" 2>&1)"
out=$(pingu "$PINGU" version 2>&1)
contains "version shows the engine" "$out" "pingu "
contains "version shows the server version" "$out" "server $(sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' "$ENGINE/server/package.json" | head -1)"
out=$(pingu "$PINGU" frobnicate 2>&1); code=$?
same "an unknown command exits 2" "2" "$code"
contains "and says how to get help" "$out" "pingu help"
out=$(pingu "$PINGU" search 2>&1); code=$?
same "search without a query exits 2" "2" "$code"

echo "== paths =="
D1="$ROOT/data-one"; D2="$ROOT/data-two"; mkdir -p "$D1" "$D2"
out=$(pingu PINGU_DATA_DIR="$D1" PINGU_CREW_DIR="$D2" "$PINGU" paths)
contains "PINGU_DATA_DIR is used and named" "$out" "$D1  (PINGU_DATA_DIR)"
contains "the engine is the checkout" "$out" "engine       $ENGINE"
contains "the server unit is named" "$out" "pingu-server.service"
out=$(pingu PINGU_CREW_DIR="$D2" "$PINGU" paths)
contains "PINGU_CREW_DIR still works and is flagged as the old name" "$out" "PINGU_CREW_DIR (old name)"
out=$(pingu "$PINGU" paths)
contains "with nothing set it is ~/.pingu" "$out" "$HOME_X/.pingu  (default (~/.pingu))"
out=$(pingu "$PINGU" paths --data-dir "$D1")
contains "--data-dir says so" "$out" "$D1  (--data-dir)"
printf 'PINGU_OWNER_NAME=Alex\n' > "$D2/pingu.env"
mkdir -p "$D2/bin"; ln -s "$PINGU" "$D2/bin/pingu"
out=$(pingu "$D2/bin/pingu" paths)
contains "a symlink in DATA/bin finds its data dir" "$out" "$D2  (the folder this command was started from)"
printf '{"heartbeat":{},"morning-brief":{}}' > "$D2/schedules.json"
out=$(pingu PINGU_DATA_DIR="$D2" "$PINGU" paths --json)
contains "--json lists the timers" "$out" '"pingu-morning-brief.timer"'
out=$(pingu PINGU_DATA_DIR="$D2" PINGU_INSTALL_OS=Darwin PINGU_BUNDLE_PREFIX=org.example "$PINGU" paths)
contains "macOS names launchd labels" "$out" "org.example.pingu-heartbeat"

echo "== init: prerequisites =="
D="$ROOT/data-missing-claude"
out=$(pingu PINGU_CLAUDE_BIN=no-such-claude "$PINGU" init --yes --no-install --data-dir "$D" 2>&1); code=$?
same "a missing claude fails init" "1" "$code"
contains "with the fix line" "$out" "Install Claude Code"
absent "and writes nothing" "$D"
mkdir -p "$ROOT/home-nologin/.claude"
out=$(pingu HOME="$ROOT/home-nologin" "$PINGU" init --yes --no-install --data-dir "$D" 2>&1); code=$?
same "no Claude login fails init" "1" "$code"
contains "and says how to log in" "$out" "/login"
out=$(pingu PINGU_OWNER_NAME=Alex PINGU_TZ=Mars/Olympus "$PINGU" init --yes --no-install --data-dir "$D" 2>&1); code=$?
same "a bad time zone is refused" "2" "$code"
contains "and named" "$out" "Mars/Olympus"
absent "and nothing is written" "$D"

echo "== init: dry run =="
D="$ROOT/data-dry"
out=$(pingu "$PINGU" init --yes --no-install --dry-run --data-dir "$D" 2>&1); code=$?
same "dry run exits 0" "0" "$code"
contains "dry run prints the plan" "$out" "Plan (dry run, nothing is written)"
absent "dry run writes nothing" "$D"

echo "== init: --yes --no-install =="
D="$ROOT/data-real"
out=$(pingu "$PINGU" init --yes --no-install --data-dir "$D" 2>&1); code=$?
same "init exits 0" "0" "$code"
contains "init says what it made" "$out" "Created $D"
same "pingu.env is private" "600" "$(mode "$D/pingu.env")"
same "secrets/ is private" "700" "$(mode "$D/secrets")"
contains "pingu.env has the owner" "$(cat "$D/pingu.env")" "PINGU_OWNER_NAME=Alex"
contains "pingu.env has the login" "$(cat "$D/pingu.env")" "PINGU_ALLOWED_LOGINS=alex@example.com"
contains "pingu.env has the zone" "$(cat "$D/pingu.env")" "PINGU_TZ=Europe/London"
exists "the template is copied" "$D/bots.json"
exists "the lead role is copied" "$D/roles/chief-of-staff.md"
if [ -x "$D/checks.d/10-example.sh" ]; then pass "example check scripts keep their exec bit"; else fail "example check scripts keep their exec bit"; fi
exists "accounts.json is written" "$D/accounts.json"
contains "accounts.json lists the logged-in dir" "$(cat "$D/accounts.json")" '.claude'
same "the data dir is a git repo with one commit" "1" "$(git -C "$D" rev-list --count HEAD)"
same "nothing secret is tracked" "" "$(git -C "$D" ls-files | grep -E '^pingu\.env$|^secrets/' || true)"
same "the working tree is clean after the first commit" "" "$(git -C "$D" status --porcelain)"
absent "no server unit was installed" "$ROOT/units"
out=$(pingu "$PINGU" init --yes --no-install --data-dir "$D" 2>&1); code=$?
same "a second init into the same dir is refused" "1" "$code"
contains "with a pointer to --force-merge" "$out" "--force-merge"

echo "== init: --force-merge keeps what is there =="
D="$ROOT/data-merge"; mkdir -p "$D/memory"
printf 'my own notes\n' > "$D/memory/MEMORY.md"
printf '{"mine":true}\n' > "$D/bots.json"
out=$(pingu "$PINGU" init --yes --no-install --force-merge --data-dir "$D" 2>&1); code=$?
same "merge exits 0" "0" "$code"
same "an existing file is never overwritten" "my own notes" "$(cat "$D/memory/MEMORY.md")"
same "another existing file stays too" '{"mine":true}' "$(cat "$D/bots.json")"
exists "missing files are added" "$D/schedules.json"

echo "== init: a custom lead bot =="
D="$ROOT/data-lead"
out=$(pingu PINGU_LEAD_BOT=alex-assistant "$PINGU" init --yes --no-install --data-dir "$D" 2>&1); code=$?
same "init with another lead bot exits 0" "0" "$code"
exists "its role file is named after it" "$D/roles/alex-assistant.md"
absent "the example name is gone" "$D/roles/chief-of-staff.md"
contains "bots.json names it" "$(cat "$D/bots.json")" '"alex-assistant"'
contains "pingu.env names it" "$(cat "$D/pingu.env")" "PINGU_LEAD_BOT=alex-assistant"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" doctor --no-service 2>&1); code=$?
same "doctor accepts the custom lead bot" "0" "$code"

echo "== init: a time zone and quoting =="
D="$ROOT/data-quote"
pingu PINGU_OWNER_NAME="Alex O'Brien" PINGU_CITY="New York" PINGU_TZ=America/New_York "$PINGU" init --yes --no-install --data-dir "$D" > /dev/null 2>&1
out=$(env -i bash -c 'set -a; . "$1"; echo "$PINGU_OWNER_NAME|$PINGU_CITY"' x "$D/pingu.env")
same "pingu.env survives being sourced by a shell" "Alex O'Brien|New York" "$out"

echo "== init: interactive answers =="
D="$ROOT/data-ask"
out=$(printf 'Sam Jones\nAsia/Tokyo\nTokyo\nsam@example.com\n\n%s\n' "$HOME_X/.claude" | pingu env -u PINGU_OWNER_NAME "$PINGU" init --no-install --data-dir "$D" 2>&1); code=$?
same "init reads answers from stdin" "0" "$code"
contains "owner from the prompt" "$(cat "$D/pingu.env")" "PINGU_OWNER_NAME='Sam Jones'"
contains "zone from the prompt" "$(cat "$D/pingu.env")" "PINGU_TZ=Asia/Tokyo"
contains "login from the prompt" "$(cat "$D/pingu.env")" "PINGU_ALLOWED_LOGINS=sam@example.com"
contains "blank answer takes the default lead bot" "$(cat "$D/pingu.env")" "PINGU_LEAD_BOT=chief-of-staff"

echo "== doctor: offline subset =="
D="$ROOT/data-real"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" doctor --no-service 2>&1); code=$?
same "doctor --no-service passes on a fresh init" "0" "$code"
contains "doctor says so" "$out" "All checks passed"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" doctor --no-service --json 2>&1)
contains "--json has results" "$out" '"level": "ok"'
chmod 644 "$D/pingu.env"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" doctor --no-service 2>&1); code=$?
same "a world-readable pingu.env fails" "1" "$code"
contains "with the fix" "$out" "chmod 600"
chmod 600 "$D/pingu.env"
rm "$D/roles/chief-of-staff.md"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" doctor --no-service 2>&1); code=$?
same "a missing lead role fails" "1" "$code"
contains "and names the file" "$out" "roles/chief-of-staff.md is missing"
git -C "$D" checkout -q -- roles/chief-of-staff.md
sed -i.bak 's/^PINGU_ALLOWED_LOGINS=.*/PINGU_ALLOWED_LOGINS=/' "$D/pingu.env"; rm -f "$D/pingu.env.bak"
out=$(pingu PINGU_ALLOWED_LOGINS= PINGU_DATA_DIR="$D" "$PINGU" doctor --no-service 2>&1); code=$?
same "an empty PINGU_ALLOWED_LOGINS fails" "1" "$code"
contains "and says so" "$out" "PINGU_ALLOWED_LOGINS is empty"
printf 'PINGU_ALLOWED_LOGINS=alex@example.com\n' >> "$D/pingu.env"
git -C "$D" add -f pingu.env
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" doctor --no-service 2>&1); code=$?
same "a tracked pingu.env fails" "1" "$code"
contains "and names it" "$out" "secrets are tracked in git: pingu.env"
git -C "$D" rm -q --cached pingu.env
printf '{ broken' > "$D/accounts.json"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" doctor --no-service 2>&1); code=$?
same "broken accounts.json fails" "1" "$code"
contains "and says why" "$out" "accounts.json is not valid JSON"
out=$(pingu PINGU_DATA_DIR="$ROOT/nowhere" "$PINGU" doctor --no-service 2>&1); code=$?
same "a missing data dir fails" "1" "$code"
contains "and points at init" "$out" "pingu init"

echo "== search =="
D="$ROOT/data-real"
printf '# Notes\n\nThe Northwind Bakery invoice is due on Friday.\n' > "$D/memory/notes.md"
printf 'quokka lives in state only\n' > "$D/state-note.txt"
mkdir -p "$D/state"; printf 'quokka\n' > "$D/state/skip.md"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" search "northwind invoice" 2>&1); code=$?
same "search finds a planted word" "0" "$code"
contains "with path and line" "$out" "memory/notes.md:3"
contains "and a snippet" "$out" "Northwind Bakery invoice"
exists "the index lives under state/search" "$D/state/search/index.db"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" search quokka --json 2>&1)
contains "--json prints the path" "$out" '"path": "state-note.txt"'
lacks "files under state/ are not indexed" "$out" "state/skip.md"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" search zzzzqqqq 2>&1); code=$?
same "no match exits 1" "1" "$code"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" search northwind --path-glob 'nowhere/*' 2>&1); code=$?
same "--path-glob excludes other folders" "1" "$code"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" search northwind --path-glob 'memory/*' 2>&1); code=$?
same "--path-glob keeps matching folders" "0" "$code"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" search northwind --rebuild --limit 1 2>&1); code=$?
same "--rebuild and --limit work" "0" "$code"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" search northwind --limit 0 2>&1); code=$?
same "a bad --limit exits 2" "2" "$code"
rm -rf "$D/state/search"
out=$(pingu PINGU_DATA_DIR="$D" "$PINGU" search northwind 2>&1); code=$?
same "a deleted index is rebuilt" "0" "$code"

echo "== init and doctor with the service (fake systemctl, fake health endpoint) =="
PORT=$(node -e 'const s=require("node:net").createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')
node -e '
const http = require("node:http");
http.createServer((req, res) => {
  res.setHeader("content-type", "application/json");
  res.end(req.url === "/api/health" ? JSON.stringify({ ok: true, version: "9.9.9", hostName: "pingu-box" }) : "{}");
}).listen(Number(process.argv[1]), "127.0.0.1");
' "$PORT" > /dev/null 2>&1 &
echo $! > "$PIDFILE"
D="$ROOT/data-full"
out=$(pingu PINGU_PORT="$PORT" "$PINGU" init --yes --data-dir "$D" 2>&1); code=$?
same "init with install exits 0" "0" "$code"
contains "the server unit was written" "$(ls "$ROOT/units")" "pingu-server.service"
contains "timers were written" "$(ls "$ROOT/units")" "pingu-heartbeat.timer"
contains "systemctl was asked to enable the server" "$(cat "$ROOT/systemctl.log")" "enable --now pingu-server.service"
contains "init reports a healthy server" "$out" "the server answers at http://127.0.0.1:$PORT (version 9.9.9)"
contains "init prints the tailscale step" "$out" "tailscale serve --bg --https=$PORT"
out=$(pingu PINGU_DATA_DIR="$D" PINGU_PORT="$PORT" "$PINGU" doctor 2>&1); code=$?
same "doctor with the service passes" "0" "$code"
contains "doctor sees the unit" "$out" "pingu-server.service installed"
contains "doctor sees the health endpoint" "$out" "server answers at http://127.0.0.1:$PORT"
rm "$ROOT/units/pingu-heartbeat.timer"
out=$(pingu PINGU_DATA_DIR="$D" PINGU_PORT="$PORT" "$PINGU" doctor 2>&1); code=$?
same "a missing timer fails doctor" "1" "$code"
contains "and names it" "$out" "routine timers are not installed"
out=$(pingu PINGU_DATA_DIR="$D" PINGU_PORT=1 "$PINGU" doctor 2>&1); code=$?
same "no health answer fails doctor" "1" "$code"
contains "and says where it looked" "$out" "no healthy answer from http://127.0.0.1:1"

echo
if [ "$fails" -eq 0 ]; then echo "all pingu CLI tests passed"; else echo "$fails FAILED"; exit 1; fi
