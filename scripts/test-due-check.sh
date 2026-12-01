#!/usr/bin/env bash
# Tests scripts/due-check.sh and bin/due-add against a stub pingu-send. No real state, no real sends.
# Usage: scripts/test-due-check.sh   (exits non-zero if any assertion fails)
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ENGINE="$(dirname "$HERE")"
CHECK="$HERE/due-check.sh"
ADD="$ENGINE/bin/due-add"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
fails=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /'; fails=$((fails + 1)); }
contains() { if printf '%s\n' "$2" | grep -qF -- "$3"; then pass "$1"; else fail "$1 (missing: $3)" "$2"; fi; }
lacks() { if printf '%s\n' "$2" | grep -qF -- "$3"; then fail "$1 (unexpected: $3)" "$2"; else pass "$1"; fi; }
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected: $2
actual:   $3"; fi; }

# Stub pingu-send: logs its args and stdin to $STUB_LOG, prints a thread id, exits $STUB_RC (default 0).
cat > "$ROOT/pingu-send" <<'EOF'
#!/usr/bin/env bash
{ echo "ARGS: $*"; echo "STDIN: $(cat)"; } >> "$STUB_LOG"
[ "${STUB_RC:-0}" = 0 ] || { echo "stub: send failed" >&2; exit "$STUB_RC"; }
echo thr_test123
EOF
chmod +x "$ROOT/pingu-send"

NOW_ISO="2031-06-03T08:01:00+01:00"
new_case() {
  C="$ROOT/$1"; mkdir -p "$C/daily" "$C/briefs"
  export DUE_FILE="$C/due.tsv" DUE_STATE="$C/state" DAILY_DIR="$C/daily" STUB_LOG="$C/stub.log"
  export PINGU_SEND="$ROOT/pingu-send" PINGU_ENV_FILE="$ROOT/no-pingu.env" PINGU_TZ=Europe/Lisbon
  export DUE_NOW; DUE_NOW=$(date -d "$NOW_ISO" +%s)
  unset STUB_RC
  : > "$STUB_LOG"
  printf 'Do the release.\nSecond line.\n' > "$C/briefs/plan-a.md"
}
tab() { local IFS=$'\t'; printf '%s\n' "$*"; }
sends() { grep -c '^ARGS:' "$STUB_LOG"; }

echo "== 1: due and within window: sent once =="
new_case one
tab 2031-06-03T06:30:00+01:00 example-lead thr_abc "$C/briefs/plan-a.md" "--model claude-opus-5-5 --effort xhigh" 2031-06-03T09:00:00+01:00 > "$DUE_FILE"
out=$(bash "$CHECK"); [ -z "$out" ] && pass "tick 1: silent on stdout" || fail "tick 1: silent on stdout" "$out"
same "tick 1: one send" 1 "$(sends)"
log=$(cat "$STUB_LOG")
contains "stub saw the bot" "$log" "ARGS: example-lead "
contains "stub saw the source" "$log" "--source bot:chief-of-staff"
contains "stub saw the title" "$log" '--title Due: plan-a'
contains "stub saw the thread" "$log" "--thread thr_abc"
contains "stub saw the extra flags" "$log" "--model claude-opus-5-5 --effort xhigh"
contains "stub got the brief on stdin" "$log" "STDIN: Do the release."
contains "stub got the whole brief" "$log" "$(printf 'STDIN: Do the release.\nSecond line.')"
bash "$CHECK" > /dev/null
same "tick 2: nothing more sent" 1 "$(sends)"
contains "done.log has the thread id" "$(cat "$DUE_STATE/done.log")" "thr_test123"
same "7: daily line has the expected format" "- 08:01 due-check: sent plan-a to example-lead (thr_test123), due 06:30" "$(cat "$DAILY_DIR/2031-06-03.md")"

echo "== 1b: a new thread (-) and no flags/window =="
new_case newthread
tab 2031-06-03T06:30:00+01:00 example-lead - "$C/briefs/plan-a.md" > "$DUE_FILE"
bash "$CHECK" > /dev/null
log=$(cat "$STUB_LOG")
same "one send" 1 "$(sends)"
lacks "no --thread for -" "$log" "--thread"

echo "== 2: future entry is not sent =="
new_case future
tab 2031-06-03T09:30:00+01:00 example-lead - "$C/briefs/plan-a.md" - - > "$DUE_FILE"
out=$(bash "$CHECK")
same "nothing sent" 0 "$(sends)"
[ -z "$out" ] && pass "no report" || fail "no report" "$out"
[ ! -s "$DAILY_DIR/2031-06-03.md" ] && pass "no daily line" || fail "no daily line"

echo "== 3: expired window: reported once, not sent =="
new_case expired
tab 2031-06-03T06:30:00+01:00 example-lead - "$C/briefs/plan-a.md" - 2031-06-03T07:00:00+01:00 > "$DUE_FILE"
out=$(bash "$CHECK")
same "not sent" 0 "$(sends)"
contains "tick 1: INFO report" "$out" "INFO: Due step missed its window, not sent: example-lead plan-a (due Tue 03 Jun 06:30, window ended Tue 03 Jun 07:00)"
out=$(bash "$CHECK")
[ -z "$out" ] && pass "tick 2: no second report" || fail "tick 2: no second report" "$out"
same "still not sent" 0 "$(sends)"

echo "== 4: failing send: silent, then URGENT, then sent once on recovery =="
new_case failing
tab 2031-06-03T06:30:00+01:00 example-lead - "$C/briefs/plan-a.md" - 2031-06-03T09:00:00+01:00 > "$DUE_FILE"
export STUB_RC=1
out=$(bash "$CHECK")
[ -z "$out" ] && pass "tick 1: no report" || fail "tick 1: no report" "$out"
out=$(bash "$CHECK")
contains "tick 2: URGENT report" "$out" "URGENT: Due step failed to send 2 times: example-lead plan-a (last error: stub: send failed)"
same "two attempts so far" 2 "$(sends)"
unset STUB_RC
out=$(bash "$CHECK")
[ -z "$out" ] && pass "tick 3: no report" || fail "tick 3: no report" "$out"
same "tick 3: sent (3 calls in all)" 3 "$(sends)"
bash "$CHECK" > /dev/null
same "tick 4: not sent again" 3 "$(sends)"
same "done.log has one entry" 1 "$(wc -l < "$DUE_STATE/done.log")"
same "daily line written once" 1 "$(wc -l < "$DAILY_DIR/2031-06-03.md")"

echo "== 4b: failing and then the window passes: becomes expired =="
new_case failing2
export STUB_RC=1
tab 2031-06-03T06:30:00+01:00 example-lead - "$C/briefs/plan-a.md" - 2031-06-03T09:00:00+01:00 > "$DUE_FILE"
bash "$CHECK" > /dev/null; bash "$CHECK" > /dev/null
DUE_NOW=$(date -d "2031-06-03T10:01:00+01:00" +%s) out=$(bash "$CHECK")
contains "after the window: expired report" "$out" "INFO: Due step missed its window"
unset STUB_RC

echo "== 4c: pingu-send exit 2 (bad usage) is permanent: one URGENT report, no retries =="
new_case usage
tab 2031-06-03T06:30:00+01:00 example-lead - "$C/briefs/plan-a.md" "--bogus" 2031-06-03T09:00:00+01:00 > "$DUE_FILE"
export STUB_RC=2
out=$(bash "$CHECK")
contains "tick 1: URGENT given-up report" "$out" "URGENT: Due step rejected by pingu-send (bad usage), given up, not retried: example-lead plan-a"
out=$(bash "$CHECK"); bash "$CHECK" > /dev/null
[ -z "$out" ] && pass "tick 2: no repeat report" || fail "tick 2: no repeat report" "$out"
same "sent (and rejected) only once" 1 "$(sends)"
unset STUB_RC

echo "== 4c2: pingu-send exit 3 (turn limit) is permanent: one URGENT report, no retries =="
new_case turnlimit
tab 2031-06-03T06:30:00+01:00 example-lead thr_long "$C/briefs/plan-a.md" "--force" 2031-06-03T09:00:00+01:00 > "$DUE_FILE"
export STUB_RC=3
out=$(bash "$CHECK")
same "tick 1: exactly one report line" 1 "$(printf '%s\n' "$out" | grep -c .)"
contains "tick 1: URGENT turn-limit report" "$out" "URGENT: Due step refused, thread thr_long is at its turn limit; not retried. Start a new thread with a handover summary and re-add the step with due-add: example-lead plan-a (error: stub: send failed)"
same "giveup.log has one entry" 1 "$(wc -l < "$DUE_STATE/giveup.log")"
out=$(bash "$CHECK")
[ -z "$out" ] && pass "tick 2: no repeat report" || fail "tick 2: no repeat report" "$out"
same "sent (and refused) only once" 1 "$(sends)"
unset STUB_RC

echo "== 4d: no window: gives up after 5 failures, reported once =="
new_case giveup
tab 2031-06-03T06:30:00+01:00 example-lead - "$C/briefs/plan-a.md" > "$DUE_FILE"
export STUB_RC=1
for t in 1 2 3 4; do out=$(bash "$CHECK"); done
contains "tick 4: still the retrying report" "$out" "URGENT: Due step failed to send 4 times"
out=$(bash "$CHECK")
contains "tick 5: gave up" "$out" "URGENT: Due step gave up after 5 failures: example-lead plan-a (last error: stub: send failed)"
out=$(bash "$CHECK")
[ -z "$out" ] && pass "tick 6: silent" || fail "tick 6: silent" "$out"
same "five attempts in all, none after giving up" 5 "$(sends)"
unset STUB_RC
bash "$CHECK" > /dev/null
same "recovering stub does not revive a given-up entry" 5 "$(sends)"

echo "== 4e: with a window it keeps retrying past 5 failures =="
new_case window5
tab 2031-06-03T06:30:00+01:00 example-lead - "$C/briefs/plan-a.md" - 2031-06-03T09:00:00+01:00 > "$DUE_FILE"
export STUB_RC=1
for t in 1 2 3 4 5 6; do out=$(bash "$CHECK"); done
contains "tick 6: still retrying" "$out" "URGENT: Due step failed to send 6 times"
same "six attempts" 6 "$(sends)"
unset STUB_RC

echo "== 5: missing brief at send time counts as a failure =="
new_case nobrief
tab 2031-06-03T06:30:00+01:00 example-lead - "$C/briefs/gone.md" > "$DUE_FILE"
out=$(bash "$CHECK")
[ -z "$out" ] && pass "tick 1: no report" || fail "tick 1: no report" "$out"
out=$(bash "$CHECK")
contains "tick 2: URGENT report" "$out" "URGENT: Due step failed to send 2 times: example-lead gone (last error: brief file missing or empty: $C/briefs/gone.md)"
same "never called the stub" 0 "$(sends)"
printf 'now it exists\n' > "$C/briefs/gone.md"
bash "$CHECK" > /dev/null
same "sent once the brief appears" 1 "$(sends)"

echo "== 5b: a bad line is reported once and never sent =="
new_case bad
tab not-a-time example-lead - "$C/briefs/plan-a.md" > "$DUE_FILE"
printf '# a comment\n\n' >> "$DUE_FILE"
out=$(bash "$CHECK")
contains "INFO bad line" "$out" "INFO: Bad line in state/due.tsv, skipped: not-a-time | example-lead"
out=$(bash "$CHECK")
[ -z "$out" ] && pass "second tick: no repeat" || fail "second tick: no repeat" "$out"
same "not sent" 0 "$(sends)"

echo "== 6: due-add =="
new_case add
export BOTS_JSON="$ROOT/bots.json"
echo '{"_note":"x","example-lead":{"name":"W"},"chief-of-staff":{"name":"C"}}' > "$BOTS_JSON"
cd "$C" || exit 1
rc=0; msg=$(bash "$ADD" 2031-06-03T06:30:00+01:00 example-lead - briefs/missing.md 2>&1) || rc=$?
same "missing brief: exit 2" 2 "$rc"; contains "missing brief: message" "$msg" "brief file not found"
rc=0; msg=$(bash "$ADD" tomorrow-ish example-lead - briefs/plan-a.md 2>&1) || rc=$?
same "bad time: exit 2" 2 "$rc"; contains "bad time: message" "$msg" "can't read the time"
rc=0; msg=$(bash "$ADD" 2031-06-03T06:30:00 example-lead - briefs/plan-a.md 2>&1) || rc=$?
same "time without offset: exit 2" 2 "$rc"
rc=0; msg=$(bash "$ADD" 2031-06-03T06:30:00+01:00 nobody - briefs/plan-a.md 2>&1) || rc=$?
same "unknown bot: exit 2" 2 "$rc"; contains "unknown bot: message" "$msg" "unknown bot 'nobody'"
rc=0; msg=$(bash "$ADD" 2031-06-03T06:30:00+01:00 example-lead abc123 briefs/plan-a.md 2>&1) || rc=$?
same "bad thread id: exit 2" 2 "$rc"
rc=0; msg=$(bash "$ADD" --until 2031-06-03T06:00:00+01:00 2031-06-03T06:30:00+01:00 example-lead - briefs/plan-a.md 2>&1) || rc=$?
same "until before when: exit 2" 2 "$rc"
rc=0; msg=$(bash "$ADD" 2031-06-03T06:30:00+01:00 example-lead - $'briefs/a\tb.md' 2>&1) || rc=$?
same "tab in a field: exit 2" 2 "$rc"
: > "$C/briefs/empty.md"
rc=0; msg=$(bash "$ADD" 2031-06-03T06:30:00+01:00 example-lead - briefs/empty.md 2>&1) || rc=$?
same "empty brief: exit 2" 2 "$rc"
[ ! -e "$DUE_FILE" ] && pass "rejections added nothing" || fail "rejections added nothing" "$(cat "$DUE_FILE")"

msg=$(bash "$ADD" --until 2099-01-01T00:00:00+01:00 2031-06-03T06:30:00+01:00 example-lead thr_abc briefs/plan-a.md --model claude-opus-5-5 --effort xhigh 2>&1); rc=$?
same "good entry: exit 0" 0 "$rc"
contains "good entry: echoes the line" "$msg" "Added: 2031-06-03T06:30:00+01:00 | example-lead | thr_abc |"
contains "good entry: says when it is picked up" "$msg" "first heartbeat tick after Tue 03 Jun 06:30"
contains "good entry: header comment written" "$(head -n 1 "$DUE_FILE")" "# Planned steps"
same "good entry: one data line" 1 "$(grep -vc '^#' "$DUE_FILE")"
contains "--list shows it" "$(bash "$ADD" --list)" "example-lead | thr_abc"
cd "$HERE" || exit 1
out=$(bash "$CHECK")
same "round trip: sent by the checker" 1 "$(sends)"
log=$(cat "$STUB_LOG")
contains "round trip: flags" "$log" "--thread thr_abc --model claude-opus-5-5 --effort xhigh"
contains "round trip: brief text" "$log" "STDIN: Do the release."
contains "--list is empty after the send" "$(bash "$ADD" --list)" "No pending due steps."
bash "$ADD" 2020-01-01T00:00:00+01:00 chief-of-staff - "$C/briefs/plan-a.md" 2> "$C/warn.txt" > /dev/null
contains "past time warns" "$(cat "$C/warn.txt")" "in the past"
same "outside-repo brief is stored absolute" "$C/briefs/plan-a.md" "$(tail -n 1 "$DUE_FILE" | cut -f4)"
B="$C/briefs/plan-a.md"; before=$(wc -l < "$DUE_FILE")
rc=0; msg=$(bash "$ADD" 2031-06-03T06:30:00+01:00 example-lead - "$B" --wait 2>&1) || rc=$?
same "flag --wait: exit 2" 2 "$rc"; contains "flag --wait: message" "$msg" "flag '--wait' is not allowed"
rc=0; msg=$(bash "$ADD" 2031-06-03T06:30:00+01:00 example-lead - "$B" --read-only 2>&1) || rc=$?
same "unknown flag: exit 2" 2 "$rc"
rc=0; msg=$(bash "$ADD" 2031-06-03T06:30:00+01:00 example-lead - "$B" --model 2>&1) || rc=$?
same "flag --model without a value: exit 2" 2 "$rc"
rc=0; msg=$(bash "$ADD" 2031-06-03T06:30:00+01:00 example-lead - "$B" --model --effort high 2>&1) || rc=$?
same "flag --model followed by a flag: exit 2" 2 "$rc"
rc=0; msg=$(bash "$ADD" 2031-06-03T06:30:00+01:00 example-lead - "$B" --until 2099-01-01T00:00:00+01:00 2>&1) || rc=$?
same "--until after the positionals: exit 2" 2 "$rc"; contains "--until after the positionals: helpful message" "$msg" "put --until <ISO> before <when-ISO>"
rc=0; msg=$(bash "$ADD" --until 2020-01-01T07:00:00+01:00 2020-01-01T06:30:00+01:00 example-lead - "$B" 2>&1) || rc=$?
same "--until already in the past: exit 2" 2 "$rc"; contains "--until already in the past: message" "$msg" "window already over"
same "rejected flags and a past window added nothing" "$before" "$(wc -l < "$DUE_FILE")"
rc=0; msg=$(bash "$ADD" 2031-06-03T06:30:00+01:00 example-lead - "$B" --model claude-opus-5-5 --effort high --fast --no-fast --force 2>&1) || rc=$?
same "all allowed flags: exit 0" 0 "$rc"
same "allowed flags are stored in order" "--model claude-opus-5-5 --effort high --fast --no-fast --force" "$(tail -n 1 "$DUE_FILE" | cut -f5)"
unset BOTS_JSON

echo "== 6b: due-add reached through a symlink in a data dir writes to that data dir =="
W="$ROOT/data6b"; mkdir -p "$W/bin" "$W/briefs" "$W/state"
ln -s "$ADD" "$W/bin/due-add"
: > "$W/pingu.env"
echo '{"example-lead":{"name":"W"}}' > "$W/bots.json"
echo 'brief text' > "$W/briefs/x.md"
out=$(cd "$ROOT" && env -u DUE_FILE -u DUE_STATE -u BOTS_JSON -u PINGU_DATA_DIR -u PINGU_CREW_DIR -u PINGU_ENV_FILE bash "$W/bin/due-add" 2099-01-01T06:30:00+01:00 example-lead - briefs/x.md 2>&1); rc=$?
same "symlink: exit 0" 0 "$rc"
contains "symlink: the line is in the data dir's state/due.tsv" "$(cat "$W/state/due.tsv" 2>/dev/null)" "example-lead"
[ ! -e "$ENGINE/state/due.tsv" ] && pass "symlink: nothing written to the engine checkout" || fail "symlink: wrote into the engine checkout"
same "symlink: the relative brief is stored relative to the data dir" "briefs/x.md" "$(tail -n 1 "$W/state/due.tsv" | cut -f4)"
W2="$ROOT/data6b2"; mkdir -p "$W2/briefs"
echo '{"example-lead":{}}' > "$W2/bots.json"; echo hi > "$W2/briefs/y.md"
out=$(cd "$ROOT" && env -u DUE_FILE -u DUE_STATE -u BOTS_JSON PINGU_DATA_DIR="$W2" PINGU_ENV_FILE="$ROOT/no-pingu.env" bash "$ADD" 2099-01-01T06:30:00+01:00 example-lead - briefs/y.md 2>&1); rc=$?
same "PINGU_DATA_DIR: exit 0" 0 "$rc"
contains "PINGU_DATA_DIR: the line is in that data dir" "$(cat "$W2/state/due.tsv" 2>/dev/null)" "briefs/y.md"

echo "== 8: --dry-run writes nothing and calls nothing =="
new_case dry
tab 2031-06-03T06:30:00+01:00 example-lead - "$C/briefs/plan-a.md" > "$DUE_FILE"
tab 2031-06-03T06:30:00+01:00 example-lead - "$C/briefs/plan-b.md" - 2031-06-03T07:00:00+01:00 >> "$DUE_FILE"
tab junk >> "$DUE_FILE"
out=$(bash "$CHECK" --dry-run)
contains "dry run says what it would send" "$out" "INFO: [dry-run] would send plan-a to example-lead"
contains "dry run says what would expire" "$out" "missed its window, not sent: example-lead plan-b"
same "stub never called" 0 "$(sends)"
[ ! -e "$DUE_STATE" ] && pass "no state dir created" || fail "no state dir created" "$(ls -A "$DUE_STATE")"
[ -z "$(ls -A "$DAILY_DIR")" ] && pass "no daily line" || fail "no daily line"
bash "$CHECK" > /dev/null
same "a real run afterwards still sends" 1 "$(sends)"

echo "== 9: concurrent run exits 0 without sending =="
new_case lock
tab 2031-06-03T06:30:00+01:00 example-lead - "$C/briefs/plan-a.md" > "$DUE_FILE"
mkdir -p "$DUE_STATE"
(
  exec 8> "$DUE_STATE/.lock"
  flock -n 8 || exit 1
  bash "$CHECK"; echo "rc=$?" > "$C/rc.txt"
)
same "second invocation exits 0" "rc=0" "$(cat "$C/rc.txt")"
same "second invocation sent nothing" 0 "$(sends)"
bash "$CHECK" > /dev/null
same "once the lock is free it sends" 1 "$(sends)"

echo "== quiet hours and away mode do not hold a send back =="
new_case quiet
tab 2031-06-03T03:30:00+01:00 example-lead - "$C/briefs/plan-a.md" > "$DUE_FILE"
DUE_NOW=$(date -d "2031-06-03T03:01:00+01:00" +%s) HOME="$C" bash "$CHECK" > /dev/null
touch "$C/.pingu-away"
DUE_NOW=$(date -d "2031-06-03T03:31:00+01:00" +%s) HOME="$C" bash "$CHECK" > /dev/null
same "sent at 03:31 with ~/.pingu-away present" 1 "$(sends)"

echo
if [ "$fails" -eq 0 ]; then echo "ALL PASSED"; else echo "$fails FAILED"; exit 1; fi
