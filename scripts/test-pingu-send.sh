#!/usr/bin/env bash
# Tests the --thread turn limit in bin/pingu-send against a mock Pingu
# server on a random localhost port: refused at 15 earlier turns from the sender, --force (bot senders
# hard-capped at 30, heartbeat and schedule unlimited), pinned
# threads, --source with the legacy owner alias, new threads, a failing thread GET, turns from other sources, and that
# stdout stays just the thread id. Never touches the real server. Exits non-zero if any assertion fails.
# Usage: scripts/test-pingu-send.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SEND="$HERE/../bin/pingu-send"
ROOT="$(mktemp -d)"
trap 'kill "$SRV" 2>/dev/null; rm -rf "$ROOT"' EXIT
fails=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /'; fails=$((fails + 1)); }
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi; }
contains() { if printf '%s\n' "$2" | grep -qF -- "$3"; then pass "$1"; else fail "$1 (missing: $3)" "$2"; fi; }

# Mock server. Thread ids pick the GET answer: t<N> = N earlier user turns from bot:x (plus noise
# from other sources and assistant turns), p<N> = same but pinned, t404 / t500 = errors, tbad =
# invalid JSON (t404 makes pingu-send exit 4, no such thread), tother = 20 turns from other sources only, tserver = 14 turns plus server-made child
# reports and a restart continuation in the same source. POSTs and GETs are logged one per line.
cat > "$ROOT/mock.js" <<'EOF'
const http = require('node:http');
const fs = require('node:fs');
const log = process.argv[2];
const msgs = (n, source) => Array.from({ length: n }, () => ({ role: 'user', meta: { source } }));
http.createServer((req, res) => {
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    fs.appendFileSync(log, `${req.method} ${req.url}\n`);
    const send = (code, text) => { res.writeHead(code, { 'content-type': 'application/json' }); res.end(text); };
    const note = /^\/api\/threads\/([^/]+)\/notes$/.exec(req.url);
    if (req.method === 'POST' && note) {
      const b = JSON.parse(body);
      fs.appendFileSync(log, `NOTE id=${note[1]} alert=${b.alert ?? ''} resolve=${b.resolve ?? ''} title=${b.title ?? ''} text=${b.text}\n`);
      if (note[1] === 't404') return send(404, '{"error":"thread not found"}');
      if (note[1] === 'troute') return send(404, '{"error":"not found"}');
      if (note[1] === 't500') return send(500, '{"error":"boom"}');
      return send(200, JSON.stringify({ id: note[1] }));
    }
    if (req.method === 'POST') {
      const b = JSON.parse(body);
      fs.appendFileSync(log, `BODY source=${b.source} thread=${b.threadId ?? ''} quiet=${b.quiet ?? ''}\n`);
      return send(200, JSON.stringify({ threadId: b.threadId || 'newthread' }));
    }
    const id = req.url.split('/').pop();
    if (id === 't404') return send(404, '{"error":"no such thread"}');
    if (id === 't500') return send(500, '{"error":"boom"}');
    if (id === 'tbad') return send(200, 'not json');
    let m = /^([tp])(\d+)$/.exec(id);
    let messages = [];
    const pinned = Boolean(m && m[1] === 'p');
    if (m) messages = [...msgs(+m[2], 'bot:x'), ...msgs(30, 'steve'), ...msgs(5, 'schedule'), { role: 'assistant', meta: { source: 'bot:x' } }];
    m = /^([hc])(\d+)$/.exec(id);
    if (m) messages = msgs(+m[2], m[1] === 'h' ? 'heartbeat' : 'schedule');
    if (id === 'tother') messages = [...msgs(20, 'steve'), ...msgs(20, 'heartbeat')];
    if (id === 'tserver') messages = [...msgs(14, 'bot:x'), ...msgs(10, 'bot:x').map((x) => ({ ...x, meta: { ...x.meta, childThreadId: 'c' } })), { role: 'user', meta: { source: 'bot:x', autoContinue: 1 } }];
    send(200, JSON.stringify({ thread: { id, pinned }, messages }));
  });
}).listen(0, '127.0.0.1', function () { console.log(this.address().port); });
EOF
LOG="$ROOT/server.log"; : > "$LOG"
node "$ROOT/mock.js" "$LOG" > "$ROOT/port" &
SRV=$!
for _ in $(seq 50); do [ -s "$ROOT/port" ] && break; sleep 0.1; done
export PINGU_URL="http://127.0.0.1:$(cat "$ROOT/port")"
unset PINGU_BOT PINGU_LEAD_BOT PINGU_THREAD_ID

# run <args...>: prompt on stdin; sets OUT, ERR, CODE, and POSTS (POST count since the last call).
run() {
  : > "$LOG"
  OUT=$(echo "hello" | "$SEND" "$@" 2> "$ROOT/err"); CODE=$?
  ERR=$(cat "$ROOT/err")
  POSTS=$(grep -c '^POST ' "$LOG"); GETS=$(grep -c '^GET ' "$LOG")
}

run chief-of-staff --thread t15 --source bot:x
same "15 earlier turns from bot:x: exit 3" "3" "$CODE"
same "15 earlier turns: nothing POSTed" "0" "$POSTS"
same "15 earlier turns: stdout empty" "" "$OUT"
contains "15 earlier turns: says the count and limit" "$ERR" "thread t15 already has 15 turns from bot:x (limit 15)"
contains "15 earlier turns: points at a new thread and --force" "$ERR" "or pass --force"
contains "15 earlier turns: asks for a handover summary" "$ERR" "tart a new thread with a handover summary"
contains "15 earlier turns: --force only reaches 30 for bot senders" "$ERR" "--force only reaches 30 turns for bot senders"

run chief-of-staff --thread t15 --source bot:x --force
same "15 turns with --force: exit 0" "0" "$CODE"
same "15 turns with --force: POSTed once" "1" "$POSTS"
same "15 turns with --force: stdout is only the thread id" "t15" "$OUT"
contains "15 turns with --force: count noted" "$ERR" "thread t15: 15 earlier turns from bot:x, --force"

run chief-of-staff --thread t29 --source bot:x --force
same "29 turns from bot:x with --force: sends" "0 1 t29" "$CODE $POSTS $OUT"

for id in t30 t45; do
  run chief-of-staff --thread $id --source bot:x --force
  same "$id from bot:x with --force: exit 3, nothing POSTed" "3 0 " "$CODE $POSTS $OUT"
  contains "$id from bot:x with --force: hard limit named" "$ERR" "(hard limit 30, even with --force)"
  contains "$id from bot:x with --force: asks for a handover summary" "$ERR" "tart a new thread with a handover summary"
done
run chief-of-staff --thread t30 --source bot:x
same "30 turns from bot:x without --force: exit 3, nothing POSTed" "3 0" "$CODE $POSTS"
contains "30 turns without --force: asks for a handover summary" "$ERR" "handover summary"

run chief-of-staff --thread p45 --source bot:x --force
same "pinned thread with 45 turns and --force: sends" "0 1" "$CODE $POSTS"
run chief-of-staff --thread p45 --source bot:x
same "pinned thread with 45 turns, no --force: sends" "0 1" "$CODE $POSTS"

for src in heartbeat schedule; do
  id=h45; [ "$src" = schedule ] && id=c45
  run chief-of-staff --thread $id --source $src --force
  same "45 turns from $src with --force: sends, unlimited" "0 1 $id" "$CODE $POSTS $OUT"
  run chief-of-staff --thread $id --source $src
  same "45 turns from $src without --force: exit 3" "3 0" "$CODE $POSTS"
done

run chief-of-staff --thread t14 --source bot:x
same "14 earlier turns: exit 0" "0" "$CODE"
same "14 earlier turns: POSTed" "1" "$POSTS"
same "14 earlier turns: stdout is only the thread id" "t14" "$OUT"
contains "14 earlier turns: count noted" "$ERR" "thread t14: 14 earlier turns from bot:x"

run chief-of-staff --thread p20 --source bot:x
same "pinned thread with 20 turns: sends" "0 1" "$CODE $POSTS"
contains "pinned thread: noted as pinned" "$ERR" "20 earlier turns from bot:x, pinned"

run chief-of-staff --thread t40 --source steve
same "--source steve: sends with no GET" "0 1 0" "$CODE $POSTS $GETS"
same "--source steve: no turn note" "" "$ERR"

run chief-of-staff --thread t40 --source owner
same "--source owner: sends with no GET" "0 1 0" "$CODE $POSTS $GETS"
same "--source owner: no turn note" "" "$ERR"

run chief-of-staff --title "New thing" --source bot:x
same "no --thread: sends with no GET" "0 1 0" "$CODE $POSTS $GETS"
same "no --thread: stdout is the new thread id" "newthread" "$OUT"
same "no --thread: no turn note" "" "$ERR"

run chief-of-staff --thread t404 --source bot:x
same "GET for t404 (thread deleted): exit 4, nothing POSTed" "4 0" "$CODE $POSTS"
contains "GET for t404: says so" "$ERR" "no such thread t404"
run chief-of-staff --thread t404 --source bot:x --force
same "--force still finds a deleted thread: exit 4, nothing POSTed" "4 0" "$CODE $POSTS"

for id in t500 tbad; do
  run chief-of-staff --thread $id --source bot:x
  same "GET for $id fails: still sends" "0 1 $id" "$CODE $POSTS $OUT"
  contains "GET for $id fails: one-line note on stderr" "$ERR" "sending anyway"
  same "GET for $id fails: note is one line" "1" "$(printf '%s\n' "$ERR" | wc -l | tr -d ' ')"
done

run chief-of-staff --thread tother --source bot:x
same "20 turns from other sources only: sends" "0 1" "$CODE $POSTS"
contains "other sources not counted" "$ERR" "0 earlier turns from bot:x"

run chief-of-staff --thread tserver --source bot:x
same "child reports and restart continuations not counted: sends" "0 1" "$CODE $POSTS"
contains "server-made turns left out of the count" "$ERR" "14 earlier turns from bot:x"

# The source is the one POSTed: PINGU_BOT, then the schedule default.
PINGU_BOT=x run chief-of-staff --thread t15
same "PINGU_BOT=x counts bot:x turns: refused" "3 0" "$CODE $POSTS"
run chief-of-staff --thread t15
same "default source schedule counts only schedule turns (5): sends" "0 1" "$CODE $POSTS"
contains "default source is schedule" "$ERR" "5 earlier turns from schedule"
contains "POST carries the same source" "$(cat "$LOG")" "BODY source=schedule thread=t15"

# --quiet (the customer alarm's quiet repeat): sent as quiet: true, only with --thread.
run chief-of-staff --thread t3 --source heartbeat --quiet
same "--quiet with --thread: sends" "0 1 t3" "$CODE $POSTS $OUT"
contains "--quiet: the body carries quiet: true" "$(cat "$LOG")" "BODY source=heartbeat thread=t3 quiet=true"
run chief-of-staff --thread t3 --source heartbeat
contains "no --quiet: the body has no quiet" "$(cat "$LOG")" "BODY source=heartbeat thread=t3 quiet="
case "$(cat "$LOG")" in *quiet=true*) fail "no --quiet: quiet must not be sent" ;; *) pass "no --quiet: not quiet" ;; esac
run chief-of-staff --source heartbeat --quiet
same "--quiet without --thread: exit 2, nothing POSTed" "2 0" "$CODE $POSTS"
contains "--quiet without --thread: says so" "$ERR" "--quiet needs --thread"

# Server not reachable at all: the check fails open, the send then reports the outage itself.
PINGU_URL="http://127.0.0.1:1" run chief-of-staff --thread t15 --source bot:x
same "server down: exit 1 from the send, not 3" "1" "$CODE"
contains "server down: check noted, send reports the outage" "$ERR" "sending anyway"
contains "server down: send error" "$ERR" "can't reach the Pingu server"

# pingu-note: a model-free note into a thread (POST /api/threads/<id>/notes).
NOTE="$HERE/../bin/pingu-note"
note() { : > "$LOG"; OUT=$(printf 'Fixed: it works\n' | "$NOTE" "$@" 2> "$ROOT/err"); CODE=$?; ERR=$(cat "$ROOT/err"); }
note t1
same "pingu-note: plain note prints the thread id" "0 t1" "$CODE $OUT"
contains "pingu-note: posts the text" "$(cat "$LOG")" "NOTE id=t1 alert= resolve= title= text=Fixed: it works"
note t1 --alert
contains "pingu-note --alert: flags it" "$(cat "$LOG")" "alert=true resolve="
note t1 --resolve --title "New title"
contains "pingu-note --resolve --title: both sent" "$(cat "$LOG")" "alert= resolve=true title=New title"
note t404 --alert
same "pingu-note: a deleted thread is exit 4" "4" "$CODE"
note troute
same "pingu-note: an old server's unknown-route 404 is exit 1, not 4" "1" "$CODE"
note t500
same "pingu-note: a server error is exit 1" "1" "$CODE"
contains "pingu-note: server error text" "$ERR" "boom"
note t1 --alert --resolve
same "pingu-note: --alert with --resolve is a usage error" "2" "$CODE"
note
same "pingu-note: no thread id is a usage error" "2" "$CODE"
OUT=$(printf '\n' | PINGU_URL="http://127.0.0.1:1" "$NOTE" t1 2>&1); CODE=$?
same "pingu-note: an empty note is a usage error" "2" "$CODE"
OUT=$(echo hi | PINGU_URL="http://127.0.0.1:1" "$NOTE" t1 2>&1); CODE=$?
same "pingu-note: server down is exit 1" "1" "$CODE"

echo
if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
