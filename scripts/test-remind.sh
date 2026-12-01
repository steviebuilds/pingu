#!/usr/bin/env bash
# Tests bin/remind-on, scripts/remind-fire.sh, scripts/remind-check.sh, the shared libs and the laptop Wi-Fi hook (macOS commands stubbed) against a stub pingu-send.
# No real state, no real sends. The laptop-wifi, email-from and pr-merged checks are not run (they need real machines or accounts).
# Usage: scripts/test-remind.sh   (exits non-zero if any assertion fails)
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ENGINE="$(dirname "$HERE")"
CHECK="$HERE/remind-check.sh"
ADD="$ENGINE/bin/remind-on"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
fails=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /'; fails=$((fails + 1)); }
contains() { if printf '%s\n' "$2" | grep -qF -- "$3"; then pass "$1"; else fail "$1 (missing: $3)" "$2"; fi; }
lacks() { if printf '%s\n' "$2" | grep -qF -- "$3"; then fail "$1 (unexpected: $3)" "$2"; else pass "$1"; fi; }
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected: $2
actual:   $3"; fi; }

cat > "$ROOT/pingu-send" <<'EOF'
#!/usr/bin/env bash
{ echo "ARGS: $*"; echo "STDIN: $(cat)"; } >> "$STUB_LOG"
[ "${STUB_RC:-0}" = 0 ] || { echo "stub: send failed" >&2; exit "$STUB_RC"; }
echo thr_test123
EOF
chmod +x "$ROOT/pingu-send"

NOW_ISO="2031-06-03T08:01:00+01:00"
EXP_ISO="2031-06-10T08:00:00+01:00"
new_case() {
  C="$ROOT/$1"; mkdir -p "$C/daily" "$C/briefs"
  export REMIND_FILE="$C/remind.tsv" REMIND_STATE="$C/state" DAILY_DIR="$C/daily" STUB_LOG="$C/stub.log"
  export PINGU_SEND="$ROOT/pingu-send" PINGU_ENV_FILE="$ROOT/no-pingu.env" PINGU_TZ=Europe/Lisbon PINGU_DATA_DIR="$C"
  export REMIND_NOW; REMIND_NOW=$(date -d "$NOW_ISO" +%s)
  unset STUB_RC
  : > "$STUB_LOG"
  printf 'Check the cafe Wi-Fi.\nSecond line.\n' > "$C/briefs/wifi.md"
}
tab() { local IFS=$'\t'; printf '%s\n' "$*"; }
sends() { grep -c '^ARGS:' "$STUB_LOG"; }
entry() { tab 2031-06-03T07:00:00+01:00 "$EXP_ISO" "$1" "check:$2" "$3" "$4" "$C/briefs/wifi.md" "${5:--}"; }

echo "== 1: false check sends nothing, true check sends once with the exact args =="
new_case one
entry 5 "exit 1" example-lead thr_abc "--model claude-opus-5-5 --effort xhigh" > "$REMIND_FILE"
out=$(bash "$CHECK"); [ -z "$out" ] && pass "false tick: silent" || fail "false tick: silent" "$out"
same "false tick: nothing sent" 0 "$(sends)"
same "last.tsv records exit 1" 1 "$(cut -f3 "$REMIND_STATE/last.tsv")"
entry 5 "exit 0" example-lead thr_abc "--model claude-opus-5-5 --effort xhigh" > "$REMIND_FILE"
out=$(bash "$CHECK"); [ -z "$out" ] && pass "true tick: silent on stdout" || fail "true tick: silent on stdout" "$out"
same "true tick: one send" 1 "$(sends)"
log=$(cat "$STUB_LOG")
contains "stub saw the bot, source, --owner and title" "$log" "ARGS: example-lead --source bot:chief-of-staff --owner --title Reminder: wifi --thread thr_abc --model claude-opus-5-5 --effort xhigh"
contains "stub got the whole brief on stdin" "$log" "$(printf 'STDIN: Check the cafe Wi-Fi.\nSecond line.')"
bash "$CHECK" > /dev/null
same "second tick: nothing more sent" 1 "$(sends)"
contains "done.log has the thread id" "$(cat "$REMIND_STATE/done.log")" "thr_test123"
same "daily line has the expected format" "- 08:01 remind-check: sent wifi to example-lead (thr_test123), check" "$(cat "$DAILY_DIR/2031-06-03.md")"

echo "== 1b: a new thread (-), no flags =="
new_case newthread
entry 5 "true" example-lead - > "$REMIND_FILE"
bash "$CHECK" > /dev/null
same "one send" 1 "$(sends)"
lacks "no --thread for -" "$(cat "$STUB_LOG")" "--thread"

echo "== 2: the check runs from the data dir with stdin closed, entries run one after another =="
new_case order
{ entry 5 "pwd > $C/cwd.txt; read -r x && exit 0; exit 1" example-lead -
  entry 5 "echo second >> $C/order.txt; exit 1" example-lead -
  entry 5 "echo third >> $C/order.txt; exit 1" example-lead -; } > "$REMIND_FILE"
bash "$CHECK" > /dev/null
same "stdin is /dev/null (read fails, so not fired)" 0 "$(sends)"
same "the check ran from the repo root" "$C" "$(cat "$C/cwd.txt")"
same "entries ran in file order" "second
third" "$(cat "$C/order.txt")"

echo "== 3: a check that sleeps past its timeout does not fire and is recorded as 124 =="
new_case slow
entry 1 "sleep 20; exit 0" example-lead - > "$REMIND_FILE"
start=$(date +%s)
bash "$CHECK" > /dev/null
elapsed=$(( $(date +%s) - start ))
same "not sent" 0 "$(sends)"
same "last.tsv records 124" 124 "$(cut -f3 "$REMIND_STATE/last.tsv")"
[ "$elapsed" -lt 10 ] && pass "killed within the timeout (${elapsed}s)" || fail "killed within the timeout (${elapsed}s)"

echo "== 4: expiry sends one note (not the brief), then nothing =="
new_case expiry
entry 5 "exit 1" example-lead thr_abc --force > "$REMIND_FILE"
REMIND_NOW=$(date -d "2031-06-10T09:00:00+01:00" +%s) out=$(bash "$CHECK")
[ -z "$out" ] && pass "expiry tick: silent on stdout" || fail "expiry tick: silent on stdout" "$out"
same "one send" 1 "$(sends)"
log=$(cat "$STUB_LOG")
contains "expiry note args" "$log" "ARGS: example-lead --source bot:chief-of-staff --title Reminder expired: wifi --thread thr_abc --force"
lacks "the expiry note is not sent with --owner" "$log" "--owner"
contains "expiry note names the check and the expiry in Alex's tz" "$log" 'Reminder expired: the check `exit 1` never came true before Tue 10 Jun 08:00 Europe/Lisbon.'
contains "expiry note names the brief" "$log" "The brief was $C/briefs/wifi.md. Decide whether to tell the owner or register it again."
lacks "expiry note is not the brief" "$log" "Check the cafe Wi-Fi."
REMIND_NOW=$(date -d "2031-06-10T09:05:00+01:00" +%s) bash "$CHECK" > /dev/null
same "next tick: nothing more" 1 "$(sends)"
same "expired.log has one entry" 1 "$(wc -l < "$REMIND_STATE/expired.log")"
contains "daily line for the expiry" "$(cat "$DAILY_DIR/2031-06-10.md")" "reminder for wifi expired, told example-lead"
new_case expiry-true
entry 5 "exit 0" example-lead - > "$REMIND_FILE"
REMIND_NOW=$(date -d "2031-06-10T09:00:00+01:00" +%s) bash "$CHECK" > /dev/null
lacks "past expiry a true check does not send the brief" "$(cat "$STUB_LOG")" "STDIN: Check the cafe"

echo "== 5: failing send: silent, then URGENT, then sent once on recovery =="
new_case failing
entry 5 "exit 0" example-lead - > "$REMIND_FILE"
export STUB_RC=1
out=$(bash "$CHECK"); [ -z "$out" ] && pass "tick 1: no report" || fail "tick 1: no report" "$out"
out=$(bash "$CHECK")
contains "tick 2: URGENT report" "$out" "URGENT: Reminder failed to send 2 times: example-lead wifi (last error: stub: send failed)"
unset STUB_RC
bash "$CHECK" > /dev/null
same "recovery: sent (3 calls in all)" 3 "$(sends)"
bash "$CHECK" > /dev/null
same "not sent again" 3 "$(sends)"

echo "== 5b: exit 2 and exit 3 are permanent; 5 failures give up =="
new_case usage
entry 5 "exit 0" example-lead - > "$REMIND_FILE"
export STUB_RC=2
out=$(bash "$CHECK")
contains "exit 2: URGENT given-up report" "$out" "URGENT: Reminder rejected by pingu-send (bad usage), given up, not retried: example-lead wifi"
bash "$CHECK" > /dev/null
same "exit 2: sent only once" 1 "$(sends)"
contains "exit 2: daily GAVE UP line" "$(cat "$DAILY_DIR/2031-06-03.md")" "GAVE UP sending the Reminder for wifi to example-lead"
new_case turnlimit
entry 5 "exit 0" example-lead thr_long > "$REMIND_FILE"
export STUB_RC=3
out=$(bash "$CHECK")
contains "exit 3: URGENT turn-limit report" "$out" "URGENT: Reminder refused, thread thr_long is at its turn limit; not retried."
bash "$CHECK" > /dev/null
same "exit 3: sent only once" 1 "$(sends)"
new_case giveup
entry 5 "exit 0" example-lead - > "$REMIND_FILE"
export STUB_RC=1
for t in 1 2 3 4; do out=$(bash "$CHECK"); done
out=$(bash "$CHECK")
contains "5th failure: gave up" "$out" "URGENT: Reminder gave up after 5 failures: example-lead wifi"
unset STUB_RC
bash "$CHECK" > /dev/null
same "five attempts in all, none after giving up" 5 "$(sends)"

echo "== 6: missing brief at send time counts as a failure =="
new_case nobrief
tab 2031-06-03T07:00:00+01:00 "$EXP_ISO" 5 "check:exit 0" example-lead - "$C/briefs/gone.md" - > "$REMIND_FILE"
bash "$CHECK" > /dev/null
out=$(bash "$CHECK")
contains "URGENT report" "$out" "URGENT: Reminder failed to send 2 times: example-lead gone (last error: brief file missing or empty: $C/briefs/gone.md)"
same "never called the stub" 0 "$(sends)"

echo "== 7: a bad line is reported once and never sent =="
new_case bad
tab not-a-time not-a-time x "check:exit 0" example-lead - "$C/briefs/wifi.md" - > "$REMIND_FILE"
printf '# a comment\n\n' >> "$REMIND_FILE"
out=$(bash "$CHECK")
contains "INFO bad line" "$out" "INFO: Bad line in state/remind.tsv, skipped: not-a-time | not-a-time | x"
out=$(bash "$CHECK"); [ -z "$out" ] && pass "second tick: no repeat" || fail "second tick: no repeat" "$out"
same "not sent" 0 "$(sends)"

echo "== 8: --dry-run runs checks but writes and sends nothing =="
new_case dry
entry 5 "exit 0" example-lead - > "$REMIND_FILE"
out=$(bash "$CHECK" --dry-run)
contains "dry run says what it would send" "$out" "INFO: [dry-run] would send wifi to example-lead"
same "stub never called" 0 "$(sends)"
[ ! -e "$REMIND_STATE" ] && pass "no state dir created" || fail "no state dir created" "$(ls -A "$REMIND_STATE")"
[ -z "$(ls -A "$DAILY_DIR")" ] && pass "no daily line" || fail "no daily line"
bash "$CHECK" > /dev/null
same "a real run afterwards still sends" 1 "$(sends)"

echo "== 9: concurrent run exits 0 without sending =="
new_case lock
entry 5 "exit 0" example-lead - > "$REMIND_FILE"
mkdir -p "$REMIND_STATE"
(
  exec 8> "$REMIND_STATE/.run.lock"
  flock -n 8 || exit 1
  bash "$CHECK"; echo "rc=$?" > "$C/rc.txt"
)
same "second invocation exits 0" "rc=0" "$(cat "$C/rc.txt")"
same "second invocation sent nothing" 0 "$(sends)"

echo "== 10: remind-on =="
new_case add
export BOTS_JSON="$ROOT/bots.json"
echo '{"_note":"x","example-lead":{"name":"W"},"chief-of-staff":{"name":"C"}}' > "$BOTS_JSON"
cd "$C" || exit 1
rej() { rc=0; msg=$(bash "$ADD" "$@" 2>&1) || rc=$?; }
P='wifi:Harbour Inn*'
rej "$P" nobody - briefs/wifi.md
same "unknown bot: exit 2" 2 "$rc"; contains "unknown bot: message" "$msg" "unknown bot 'nobody'"
rej "$P" example-lead abc123 briefs/wifi.md
same "bad thread: exit 2" 2 "$rc"; contains "bad thread: message" "$msg" "thread must be - or start with thr_"
rej "$P" example-lead - briefs/missing.md
same "missing brief: exit 2" 2 "$rc"; contains "missing brief: message" "$msg" "brief file not found"
: > "$C/briefs/empty.md"
rej "$P" example-lead - briefs/empty.md
same "empty brief: exit 2" 2 "$rc"
rej "" example-lead - briefs/wifi.md
same "empty pattern: exit 2" 2 "$rc"; contains "empty pattern: message" "$msg" "the event pattern is empty"
rej $'wifi:a\tb' example-lead - briefs/wifi.md
same "tab in the pattern: exit 2" 2 "$rc"; contains "tab: message" "$msg" "no tabs or line breaks"
rej $'wifi:a\nb' example-lead - briefs/wifi.md
same "newline in the pattern: exit 2" 2 "$rc"
rej --check $'exit\t1' example-lead - briefs/wifi.md
same "tab in a check: exit 2" 2 "$rc"
rej --check "" example-lead - briefs/wifi.md
same "empty check: exit 2" 2 "$rc"
rej --days 31 "$P" example-lead - briefs/wifi.md
same "--days 31: exit 2" 2 "$rc"; contains "--days 31: message" "$msg" "--days must be 1 to 30"
rej --days 0 "$P" example-lead - briefs/wifi.md
same "--days 0: exit 2" 2 "$rc"
rej --days x "$P" example-lead - briefs/wifi.md
same "--days x: exit 2" 2 "$rc"
rej --timeout 10 "$P" example-lead - briefs/wifi.md
same "--timeout without --check: exit 2" 2 "$rc"
rej --check "exit 1" --timeout 121 example-lead - briefs/wifi.md
same "--timeout 121: exit 2" 2 "$rc"
rej --days 3 --expires 2099-01-01T00:00:00+01:00 "$P" example-lead - briefs/wifi.md
same "--days with --expires: exit 2" 2 "$rc"
rej --expires 2020-01-01T00:00:00+01:00 "$P" example-lead - briefs/wifi.md
same "--expires in the past: exit 2" 2 "$rc"
rej --expires "$(date -d '+40 days' +%FT%T%:z)" "$P" example-lead - briefs/wifi.md
same "--expires over 30 days out: exit 2" 2 "$rc"
rej --expires "$(date -d '+2 days' +%FT%T)" "$P" example-lead - briefs/wifi.md
same "--expires without an offset: exit 2" 2 "$rc"
rej "$P" example-lead - briefs/wifi.md --wait
same "flag --wait: exit 2" 2 "$rc"; contains "flag --wait: message" "$msg" "flag '--wait' is not allowed"
rej "$P" example-lead - briefs/wifi.md --read-only
same "flag --read-only: exit 2" 2 "$rc"
rej "$P" example-lead - briefs/wifi.md --model
same "--model without a value: exit 2" 2 "$rc"
rej "$P" example-lead - briefs/wifi.md --days 3
same "--days after the positionals: exit 2" 2 "$rc"; contains "--days after the positionals: message" "$msg" "put it before the other arguments"
rej "$P" example-lead -
same "too few arguments: exit 2" 2 "$rc"
[ ! -e "$REMIND_FILE" ] && pass "rejections added nothing" || fail "rejections added nothing" "$(cat "$REMIND_FILE")"

msg=$(bash "$ADD" --days 2 "$P" example-lead thr_abc briefs/wifi.md --model claude-opus-5-5 --effort xhigh 2>&1); rc=$?
same "event entry: exit 0" 0 "$rc"
contains "event entry: echoes the line" "$msg" "| - | event:wifi:Harbour Inn* | example-lead | thr_abc | briefs/wifi.md | --model claude-opus-5-5 --effort xhigh"
contains "event entry: says it fires from remind-fire" "$msg" "Fires when something runs scripts/remind-fire.sh"
lacks "event entry: no check was run" "$msg" "Condition"
contains "header comment written" "$(head -n 1 "$REMIND_FILE")" "# Event reminders"
same "one data line" 1 "$(grep -vc '^#' "$REMIND_FILE")"
days_out=$(( ($(date -d "$(tail -n 1 "$REMIND_FILE" | cut -f2)" +%s) - $(date +%s) + 3600) / 86400 ))
same "--days 2 sets the expiry two days out" 2 "$days_out"
msg=$(bash "$ADD" --check "exit 1" --timeout 10 --days 2 example-lead thr_abc briefs/wifi.md 2>&1); rc=$?
same "check entry: exit 0" 0 "$rc"
contains "check entry: stored with the trigger and timeout" "$msg" "| 10 | check:exit 1 | example-lead | thr_abc |"
contains "check entry: false now" "$msg" "Condition is false now (exit 1)"
msg=$(bash "$ADD" --check "exit 0" chief-of-staff - briefs/wifi.md 2>&1)
contains "check already true: warning" "$msg" "ALREADY true"
contains "check already true: still registered" "$(tail -n 1 "$REMIND_FILE")" "check:exit 0"
default_days=$(( ($(date -d "$(tail -n 1 "$REMIND_FILE" | cut -f2)" +%s) - $(date +%s) + 3600) / 86400 ))
same "default expiry is 7 days" 7 "$default_days"
msg=$(bash "$ADD" --check "sleep 20" --timeout 1 chief-of-staff - briefs/wifi.md 2>&1)
contains "check that times out counts as false" "$msg" "Condition is false now (exit 124)"
cd "$HERE" || exit 1

echo "== 11: --list shows both kinds, pending only, with a check's last result =="
export REMIND_NOW; REMIND_NOW=$(date +%s)
list=$(bash "$ADD" --list)
same "four pending" 4 "$(printf '%s\n' "$list" | grep -c '^trigger:')"
contains "event entry listed" "$list" "trigger: event:wifi:Harbour Inn* | to: example-lead (thr_abc)"
contains "check not checked yet" "$list" "last check: not checked yet"
out=$(bash "$CHECK")
same "the pass sent only the exit 0 check, not the event entry" 1 "$(sends)"
log=$(cat "$STUB_LOG")
contains "round trip: brief text" "$log" "STDIN: Check the cafe Wi-Fi."
contains "round trip: sent to the chief of staff" "$log" "ARGS: chief-of-staff --source bot:chief-of-staff --owner --title Reminder: wifi"
list=$(bash "$ADD" --list)
same "three pending after the send" 3 "$(printf '%s\n' "$list" | grep -c '^trigger:')"
lacks "sent entry is gone from the list" "$list" "trigger: check:exit 0 "
contains "list shows the last result" "$list" "last check: exit 1 at"
contains "list shows the timed-out result" "$list" "last check: exit 124 at"
REMIND_NOW=$(( $(date +%s) + 8 * 86400 )) bash "$CHECK" > /dev/null
same "the three unsent entries expired: three notes (4 sends in all)" 4 "$(sends)"
contains "the event entry's note says event pattern" "$(cat "$STUB_LOG")" 'the event pattern `wifi:Harbour Inn*` never came true'
contains "--list is empty after expiry" "$(bash "$ADD" --list)" "No pending reminders."
unset BOTS_JSON

echo "== 12: remind-on reached through a symlink in a data dir writes to that data dir =="
W="$ROOT/data12"; mkdir -p "$W/bin" "$W/briefs" "$W/state"
ln -s "$ADD" "$W/bin/remind-on"
: > "$W/pingu.env"
echo '{"example-lead":{"name":"W"}}' > "$W/bots.json"
echo 'brief text' > "$W/briefs/x.md"
out=$(cd "$ROOT" && env -u REMIND_FILE -u REMIND_STATE -u BOTS_JSON -u PINGU_DATA_DIR -u PINGU_CREW_DIR -u PINGU_ENV_FILE bash "$W/bin/remind-on" "wifi:x*" example-lead - briefs/x.md 2>&1); rc=$?
same "symlink: exit 0" 0 "$rc"
contains "symlink: the line is in the data dir's state/remind.tsv" "$(cat "$W/state/remind.tsv" 2>/dev/null)" "example-lead"
[ ! -e "$ENGINE/state/remind.tsv" ] && pass "symlink: nothing written to the engine checkout" || fail "symlink: wrote into the engine checkout"
same "symlink: brief stored relative to the data dir" "briefs/x.md" "$(tail -n 1 "$W/state/remind.tsv" | cut -f7)"

FIRE="$HERE/remind-fire.sh"
eentry() { tab 2031-06-03T07:00:00+01:00 "$EXP_ISO" - "event:$1" "$2" "$3" "$C/briefs/wifi.md" "${4:--}"; }

echo "== 13: remind-fire: glob match, case-insensitive, once =="
new_case fire
eentry "wifi:Harbour Inn*" example-lead thr_abc "--model claude-opus-5-5 --effort xhigh" > "$REMIND_FILE"
out=$(bash "$FIRE" "wifi:harbour inn guest")
same "fire 1: summary line" "fired=1 failed=0" "$out"
same "fire 1: one send" 1 "$(sends)"
log=$(cat "$STUB_LOG")
contains "fire 1: exact args" "$log" "ARGS: example-lead --source bot:chief-of-staff --owner --title Reminder: wifi --thread thr_abc --model claude-opus-5-5 --effort xhigh"
contains "fire 1: the brief on stdin" "$log" "$(printf 'STDIN: Check the cafe Wi-Fi.\nSecond line.')"
out=$(bash "$FIRE" "wifi:Harbour Inn Guest")
same "fire 2: nothing more" "fired=0 failed=0" "$out"
same "fire 2: still one send" 1 "$(sends)"
same "events.log has both fires" 2 "$(wc -l < "$REMIND_STATE/events.log")"
contains "events.log line has the key" "$(tail -n 1 "$REMIND_STATE/events.log")" "wifi:Harbour Inn Guest"
same "daily line names the event" "- 08:01 remind-fire: sent wifi to example-lead (thr_test123), event: wifi:harbour inn guest" "$(cat "$DAILY_DIR/2031-06-03.md")"
contains "done.log has the thread id" "$(cat "$REMIND_STATE/done.log")" "thr_test123"
out=$(bash "$CHECK"); same "remind-check does not fire a finished event" 1 "$(sends)"

new_case nomatch
eentry "wifi:Harbour Inn*" example-lead - > "$REMIND_FILE"
out=$(bash "$FIRE" "wifi:Pier Net"); same "non-matching key: fired=0" "fired=0 failed=0" "$out"
out=$(bash "$FIRE" "xwifi:Harbour Inn"); same "the glob matches the whole key, not a part" "fired=0 failed=0" "$out"
same "non-matching keys send nothing" 0 "$(sends)"
out=$(bash "$CHECK"); [ -z "$out" ] && pass "remind-check skips an unexpired event entry silently" || fail "remind-check skips an unexpired event entry silently" "$out"
same "remind-check sent nothing for it" 0 "$(sends)"
out=$(bash "$FIRE" "wifi:Harbour Inn"); same "a trailing * matches the empty string" "fired=1 failed=0" "$out"

new_case two
{ eentry "wifi:Harbour*" example-lead -; eentry "WIFI:*harbour*" chief-of-staff -; eentry "wifi:Quay*" example-lead -; } > "$REMIND_FILE"
out=$(bash "$FIRE" "wifi:Harbour Inn Guest")
same "two matching entries both fire, the third does not" "fired=2 failed=0" "$out"
same "two sends" 2 "$(sends)"

new_case apostrophe
eentry "wifi:Rosa's*" example-lead - > "$REMIND_FILE"
out=$(bash "$FIRE" "wifi:Rosa's Cafe")
same "a key with an apostrophe and spaces matches" "fired=1 failed=0" "$out"

echo "== 13b: expired event entries: note from remind-check, never fired =="
new_case evexpiry
eentry "wifi:Harbour Inn*" example-lead thr_abc --force > "$REMIND_FILE"
LATE=$(date -d "2031-06-10T09:00:00+01:00" +%s)
out=$(REMIND_NOW=$LATE bash "$FIRE" "wifi:Harbour Inn Guest")
same "remind-fire does not fire it" "fired=0 failed=0" "$out"
same "nothing sent by the fire" 0 "$(sends)"
out=$(REMIND_NOW=$LATE bash "$CHECK"); [ -z "$out" ] && pass "remind-check: silent on stdout" || fail "remind-check: silent on stdout" "$out"
same "remind-check sent one expiry note" 1 "$(sends)"
log=$(cat "$STUB_LOG")
contains "note args" "$log" "ARGS: example-lead --source bot:chief-of-staff --title Reminder expired: wifi --thread thr_abc --force"
contains "note text" "$log" 'Reminder expired: the event pattern `wifi:Harbour Inn*` never came true before Tue 10 Jun 08:00 Europe/Lisbon.'
lacks "the note is not the brief" "$log" "Check the cafe Wi-Fi."
REMIND_NOW=$LATE bash "$CHECK" > /dev/null
out=$(REMIND_NOW=$LATE bash "$FIRE" "wifi:Harbour Inn Guest")
same "afterwards nothing more is sent" 1 "$(sends)"

echo "== 13c: a failed fire stays pending and remind-check retries it =="
new_case fireretry
eentry "wifi:Harbour Inn*" example-lead - > "$REMIND_FILE"
export STUB_RC=1
out=$(bash "$FIRE" "wifi:Harbour Inn Guest")
same "failed fire: summary" "fired=0 failed=1" "$out"
contains "pending.log names the event" "$(cat "$REMIND_STATE/pending.log")" "wifi:Harbour Inn Guest"
out=$(bash "$CHECK")
contains "remind-check: URGENT after the second failure" "$out" "URGENT: Reminder failed to send 2 times: example-lead wifi"
unset STUB_RC
out=$(bash "$CHECK"); [ -z "$out" ] && pass "recovered retry is silent" || fail "recovered retry is silent" "$out"
same "retried once and sent (3 calls in all)" 3 "$(sends)"
contains "retry daily line names the event" "$(cat "$DAILY_DIR/2031-06-03.md")" "remind-check: sent wifi to example-lead (thr_test123), event: wifi:Harbour Inn Guest"
bash "$CHECK" > /dev/null; out=$(bash "$FIRE" "wifi:Harbour Inn Guest")
same "no further sends" 3 "$(sends)"
new_case fireusage
eentry "wifi:*" example-lead - > "$REMIND_FILE"
STUB_RC=2 bash "$FIRE" "wifi:x" > /dev/null
out=$(bash "$FIRE" "wifi:x")
same "exit 2 from pingu-send is final" "fired=0 failed=0" "$out"
same "sent (and rejected) once" 1 "$(sends)"

echo "== 13d: bad event keys and concurrent fires =="
new_case firebad
eentry "wifi:*" example-lead - > "$REMIND_FILE"
rc=0; bash "$FIRE" "" > /dev/null 2>&1 || rc=$?; same "empty key: exit 2" 2 "$rc"
rc=0; bash "$FIRE" $'wifi:a\tb' > /dev/null 2>&1 || rc=$?; same "tab in the key: exit 2" 2 "$rc"
rc=0; bash "$FIRE" $'wifi:a\nb' > /dev/null 2>&1 || rc=$?; same "newline in the key: exit 2" 2 "$rc"
rc=0; bash "$FIRE" > /dev/null 2>&1 || rc=$?; same "no key: exit 2" 2 "$rc"
same "nothing sent" 0 "$(sends)"
[ ! -e "$REMIND_STATE/events.log" ] && pass "rejected keys are not logged" || fail "rejected keys are not logged"
bash "$FIRE" "wifi:Harbour" > "$C/o1.txt" & bash "$FIRE" "wifi:Harbour" > "$C/o2.txt" & wait
same "two concurrent fires send once" 1 "$(sends)"
same "one of them fired it" "fired=0 failed=0
fired=1 failed=0" "$(cat "$C/o1.txt" "$C/o2.txt" | sort)"

echo "== 14: the laptop Wi-Fi hook, with macOS commands stubbed =="
new_case hook
HOOK="$ENGINE/scripts/laptop-wifi/wifi-hook.sh"
S="$C/stubs"; mkdir -p "$S" "$C/rhome" "$C/wifi"
cat > "$S/ipconfig" <<'EOF'
#!/bin/bash
[ -n "${STUB_IP:-}" ] && echo "$STUB_IP"
exit 0
EOF
cat > "$S/networksetup" <<'EOF'
#!/bin/bash
echo "Preferred networks on en0:"
printf '\t%s\n' "$STUB_NET1" "Pier Net" "Harbour Inn Guest"
EOF
cat > "$S/route" <<'EOF'
#!/bin/bash
echo "    gateway: 192.168.1.1"
EOF
cat > "$S/arp" <<'EOF'
#!/bin/bash
echo "? (192.168.1.1) at ${STUB_MAC:-02:00:5e:10:00:01} on en0 ifscope [ethernet]"
EOF
cat > "$S/scutil" <<'EOF'
#!/bin/bash
cat > /dev/null
echo "    ProfileID : abc123"
EOF
cat > "$S/ssh" <<'EOF'
#!/bin/bash
echo "$*" >> "$STUB_SSH_LOG"
[ "${SSH_RC:-0}" = 0 ] || exit "$SSH_RC"
[ -z "${SSH_HANG:-}" ] || sleep "$SSH_HANG"
for last; do :; done
HOME="$STUB_RHOME" bash -c "$last"
EOF
chmod +x "$S"/*
export STUB_SSH_LOG="$C/ssh.log" STUB_RHOME="$C/rhome" STUB_IP=192.168.1.5 STUB_NET1="Rosa's Cafe  Guest"
: > "$STUB_SSH_LOG"
export PINGU_WIFI_SETTLE=0 PINGU_WIFI_RETRY_SLEEP=0 PINGU_WIFI_DIR="$C/wifi"
hook() { PATH="$S:$PATH" PINGU_SSH_HOST=pingu-box PINGU_REMOTE_ENGINE="$ENGINE" PINGU_REMOTE_DATA="$C" bash "$HOOK"; }
ssh_calls() { grep -c . "$STUB_SSH_LOG"; }
eentry "wifi:Rosa's*" example-lead - > "$REMIND_FILE"
hook
same "first run: the event reached remind-fire and sent the brief" 1 "$(sends)"
contains "ssh got the host and the BatchMode options" "$(cat "$STUB_SSH_LOG")" "-o BatchMode=yes -o ConnectTimeout=8 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 pingu-box"
contains "daily line has the exact network name" "$(cat "$DAILY_DIR/2031-06-03.md")" "event: wifi:Rosa's Cafe  Guest"
same ".last is the name and the gateway MAC" "Rosa's Cafe  Guest|02:00:5e:10:00:01" "$(cat "$C/wifi/wifi-hook.last")"
want=$(printf 'ip=192.168.1.5\tpreferred=Rosa'"'"'s Cafe  Guest|Pier Net|Harbour Inn Guest\tgateway=192.168.1.1\tmac=02:00:5e:10:00:01\tprofile=abc123\taction=sent')
contains "log line: fields and action" "$(tail -n 1 "$C/wifi/wifi-hook.log")" "$want"
hook
same "second run: no new ssh call" 1 "$(ssh_calls)"
contains "second run: logged as unchanged" "$(tail -n 1 "$C/wifi/wifi-hook.log")" "action=unchanged"
STUB_MAC=aa:aa:aa:aa:aa:aa hook
same "same name on a different gateway is a change: ssh again" 2 "$(ssh_calls)"
STUB_IP= hook
same "Wi-Fi down: no ssh call" 2 "$(ssh_calls)"
contains "Wi-Fi down: logged" "$(tail -n 1 "$C/wifi/wifi-hook.log")" "action=wifi-down"
STUB_NET1="Pier Net" SSH_RC=255 PINGU_WIFI_RETRIES=3 hook
same "ssh failing: retried 3 times" 5 "$(ssh_calls)"
same "ssh failing: .last not written" "Rosa's Cafe  Guest|aa:aa:aa:aa:aa:aa" "$(cat "$C/wifi/wifi-hook.last")"
contains "ssh failing: logged" "$(tail -n 1 "$C/wifi/wifi-hook.log")" "action=send-failed"
STUB_NET1="Pier Net" hook
same "recovery: .last written" "Pier Net|02:00:5e:10:00:01" "$(cat "$C/wifi/wifi-hook.last")"
seq 1 600 > "$C/wifi/wifi-hook.log"
hook
same "the log is trimmed to 500 lines" 500 "$(wc -l < "$C/wifi/wifi-hook.log")"
contains "the newest line survived the trim" "$(tail -n 1 "$C/wifi/wifi-hook.log")" "action="
echo "== 14b: a hung ssh attempt is killed =="
before=$(ssh_calls)
start=$(date +%s)
STUB_NET1="Corner Cafe" SSH_HANG=6 PINGU_WIFI_ATTEMPT_MAX=1 PINGU_WIFI_RETRIES=2 hook
elapsed=$(( $(date +%s) - start ))
[ "$elapsed" -lt 5 ] && pass "two hung attempts ended within about 2 s (${elapsed}s)" || fail "two hung attempts ended within about 2 s (${elapsed}s)"
same "both attempts were made" $((before + 2)) "$(ssh_calls)"
contains "the attempt is logged as failed" "$(tail -n 1 "$C/wifi/wifi-hook.log")" "action=send-failed"
contains "ssh got the keepalive options" "$(cat "$STUB_SSH_LOG")" "-o ServerAliveInterval=5 -o ServerAliveCountMax=3"
unset PINGU_WIFI_SETTLE PINGU_WIFI_RETRY_SLEEP PINGU_WIFI_DIR STUB_IP STUB_NET1 STUB_SSH_LOG STUB_RHOME

echo "== 15: give-ups reported once, pending entries past expiry, the shared lock, the budget, no commands in the daily log =="
new_case fgiveup
eentry "wifi:*" example-lead - > "$REMIND_FILE"
STUB_RC=2 bash "$FIRE" "wifi:x" > /dev/null
out=$(bash "$CHECK")
contains "a give-up made by remind-fire (exit 2) is reported by the next pass" "$out" "URGENT: Reminder rejected by pingu-send (bad usage), given up, not retried: example-lead wifi"
same "reported.log has the entry" 1 "$(wc -l < "$REMIND_STATE/reported.log")"
out=$(bash "$CHECK"); [ -z "$out" ] && pass "the give-up is reported once" || fail "the give-up is reported once" "$out"
out=$(bash "$CHECK" --dry-run); [ -z "$out" ] && pass "a reported give-up is not in the dry run either" || fail "a reported give-up is not in the dry run either" "$out"

new_case fgiveup3
eentry "wifi:*" example-lead thr_long > "$REMIND_FILE"
STUB_RC=3 bash "$FIRE" "wifi:x" > /dev/null
out=$(bash "$CHECK")
contains "exit 3 from a fire: turn-limit report" "$out" "URGENT: Reminder refused, thread thr_long is at its turn limit; not retried."

new_case fgiveup5
eentry "wifi:*" example-lead - > "$REMIND_FILE"
export STUB_RC=1
for t in 1 2 3 4 5; do bash "$FIRE" "wifi:x" > /dev/null; done
unset STUB_RC
same "five fires, five sends" 5 "$(sends)"
out=$(bash "$CHECK")
contains "the 5-failure give-up from fires is reported" "$out" "URGENT: Reminder gave up after 5 failures: example-lead wifi"
same "nothing is sent by the pass" 5 "$(sends)"
out=$(bash "$CHECK"); [ -z "$out" ] && pass "reported once" || fail "reported once" "$out"

new_case fgiveup-dry
eentry "wifi:*" example-lead - > "$REMIND_FILE"
STUB_RC=2 bash "$FIRE" "wifi:x" > /dev/null
out=$(bash "$CHECK" --dry-run)
contains "dry run says it would report" "$out" "INFO: [dry-run] would report that the Reminder for wifi to example-lead was given up"
[ ! -e "$REMIND_STATE/reported.log" ] && pass "dry run does not mark it reported" || fail "dry run does not mark it reported"

new_case ownreport
entry 5 "exit 0" example-lead - > "$REMIND_FILE"
export STUB_RC=2
out=$(bash "$CHECK")
unset STUB_RC
contains "remind-check's own give-up: reported in the pass" "$out" "URGENT: Reminder rejected by pingu-send (bad usage)"
out=$(bash "$CHECK"); [ -z "$out" ] && pass "remind-check's own give-up is not reported again" || fail "remind-check's own give-up is not reported again" "$out"

echo "== 15b: a pending event entry past its expiry is retried, not told it never came true =="
new_case pendexp
eentry "wifi:Harbour*" example-lead thr_abc > "$REMIND_FILE"
STUB_RC=1 bash "$FIRE" "wifi:Harbour Inn" > /dev/null
LATE=$(date -d "2031-06-10T09:00:00+01:00" +%s)
out=$(REMIND_NOW=$LATE bash "$CHECK"); [ -z "$out" ] && pass "past expiry: the retry is silent" || fail "past expiry: the retry is silent" "$out"
same "past expiry: the brief was sent on the retry (2 sends in all)" 2 "$(sends)"
log=$(cat "$STUB_LOG")
contains "past expiry: it is the brief" "$log" "STDIN: Check the cafe Wi-Fi."
lacks "past expiry: no expiry note" "$log" "Reminder expired"
[ ! -e "$REMIND_STATE/expired.log" ] && pass "past expiry: expired.log is empty" || fail "past expiry: expired.log is empty"
REMIND_NOW=$LATE bash "$CHECK" > /dev/null
same "afterwards nothing more is sent" 2 "$(sends)"
new_case pendexp-fail
eentry "wifi:Harbour*" example-lead thr_abc > "$REMIND_FILE"
STUB_RC=1 bash "$FIRE" "wifi:Harbour Inn" > /dev/null
export STUB_RC=1
out=$(REMIND_NOW=$LATE bash "$CHECK")
unset STUB_RC
contains "past expiry and still failing: an URGENT, not an expiry note" "$out" "URGENT: Reminder failed to send 2 times: example-lead wifi"
lacks "past expiry and still failing: no expiry note" "$(cat "$STUB_LOG")" "Reminder expired"

echo "== 15c: one lock for every send =="
new_case lockwait
eentry "wifi:*" example-lead - > "$REMIND_FILE"
mkdir -p "$REMIND_STATE"
mkfifo "$C/ready"
( exec 8> "$REMIND_STATE/.lock"; flock 8; echo go > "$C/ready"; sleep 2 ) &
read -r _ < "$C/ready"
start=$(date +%s)
out=$(bash "$FIRE" "wifi:x")
elapsed=$(( $(date +%s) - start ))
wait
same "remind-fire waits for the lock and then fires" "fired=1 failed=0" "$out"
[ "$elapsed" -ge 1 ] && pass "remind-fire really waited (${elapsed}s)" || fail "remind-fire really waited (${elapsed}s)"

new_case locktimeout
eentry "wifi:*" example-lead - > "$REMIND_FILE"
mkdir -p "$REMIND_STATE"
mkfifo "$C/ready"
( exec 8> "$REMIND_STATE/.lock"; flock 8; echo go > "$C/ready"; sleep 3 ) &
read -r _ < "$C/ready"
rc=0; REMIND_LOCK_WAIT=1 bash "$FIRE" "wifi:x" > /dev/null 2>&1 || rc=$?
wait
same "remind-fire gives up on a lock held too long: exit 1" 1 "$rc"
same "and sends nothing" 0 "$(sends)"

new_case checklock
entry 5 "exit 0" example-lead - > "$REMIND_FILE"
mkdir -p "$REMIND_STATE"
mkfifo "$C/ready"
( exec 8> "$REMIND_STATE/.lock"; flock 8; echo go > "$C/ready"; sleep 3 ) &
read -r _ < "$C/ready"
out=$(REMIND_LOCK_WAIT=1 bash "$CHECK")
wait
same "remind-check skips a send when the lock stays held" 0 "$(sends)"
[ -z "$out" ] && pass "and says nothing" || fail "and says nothing" "$out"
bash "$CHECK" > /dev/null
same "the next pass sends it" 1 "$(sends)"

new_case checkfree
entry 5 "flock -n $REMIND_STATE/.lock true" example-lead - > "$REMIND_FILE"
mkdir -p "$REMIND_STATE"
bash "$CHECK" > /dev/null
same "the shared lock is not held while a check command runs" 1 "$(sends)"

new_case racesend
eentry "wifi:*" example-lead - > "$REMIND_FILE"
STUB_RC=1 bash "$FIRE" "wifi:x" > /dev/null
bash "$FIRE" "wifi:x" > "$C/o1.txt" & bash "$CHECK" > "$C/o2.txt" & wait
same "a fire and a retry at once send the pending brief once (2 sends in all)" 2 "$(sends)"

echo "== 15d: the total budget caps each check =="
new_case budget
{ entry 30 "sleep 20; exit 0" example-lead -; entry 5 "exit 0" example-lead -; } > "$REMIND_FILE"
start=$(date +%s)
REMIND_BUDGET=2 bash "$CHECK" > /dev/null
elapsed=$(( $(date +%s) - start ))
[ "$elapsed" -lt 10 ] && pass "the 30 s check was cut to the budget (${elapsed}s)" || fail "the 30 s check was cut to the budget (${elapsed}s)"
same "the slow check is recorded as timed out" 124 "$(cut -f3 "$REMIND_STATE/last.tsv" | head -n 1)"
same "the next check waits for the next pass" 1 "$(wc -l < "$REMIND_STATE/last.tsv")"
same "and sends nothing yet" 0 "$(sends)"

echo "== 15e: check commands stay out of the daily log =="
new_case secret
entry 5 "echo secret-token-xyz > /dev/null; exit 0" example-lead - > "$REMIND_FILE"
bash "$CHECK" > /dev/null
daily_text=$(cat "$DAILY_DIR/2031-06-03.md")
lacks "a sent check's daily line has no command" "$daily_text" "secret-token-xyz"
contains "it says check" "$daily_text" "(thr_test123), check"
new_case secret-exp
entry 5 "echo secret-token-xyz > /dev/null; exit 1" example-lead - > "$REMIND_FILE"
REMIND_NOW=$(date -d "2031-06-10T09:00:00+01:00" +%s) bash "$CHECK" > /dev/null
lacks "an expiry's daily line has no command" "$(cat "$DAILY_DIR/2031-06-10.md")" "secret-token-xyz"
contains "the expiry note to the bot keeps it" "$(cat "$STUB_LOG")" "secret-token-xyz"

echo
if [ "$fails" -eq 0 ]; then echo "ALL PASSED"; else echo "$fails FAILED"; exit 1; fi
