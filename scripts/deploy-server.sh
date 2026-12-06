#!/usr/bin/env bash
# Safely deploys the Pingu server from the engine checkout's latest commit (merge to main first). Run it from the
# engine checkout the server unit runs, not from a linked git worktree; it refuses a checkout with uncommitted changes.
# Needs systemd --user (Linux). State, logs and the previous unit live in the data dir, state/pingu/.
#
#   deploy-server.sh            check server/ and bin/ are committed, run the tests, then schedule
#                               the deploy and return straight away
#   deploy-server.sh --now      the scheduled part: pause new runs (drain mode, POST /api/pause), wait
#                               until no run is active (up to PINGU_DRAIN_MAX_MIN, default 10 minutes),
#                               install the systemd unit if it changed, restart pingu-server, check it's
#                               healthy, roll back to the last good commit if it isn't
#   --force                     (either form) deploy even if this commit is already deployed and healthy
#
# A restart kills the runs in flight, and the bots are almost never all idle, so the deploy drains
# instead of waiting for a quiet moment: while it waits the server starts no new runs except the lead
# bot's, so running bots finish; queued ones survive the restart. If runs are still active at the
# cap, PINGU_DRAIN_TIMEOUT_ACTION decides: `deploy` (default) restarts anyway, the new server continues
# the interrupted runs by itself (PINGU_RESUME_INTERRUPTED) and the report names them; `abort` lifts the
# pause and restarts nothing. The pause is lifted on every path that doesn't restart (and the server
# lifts it itself when its time is up, if this script dies). The deploy runs outside the caller's run.
# The result goes back to the thread that asked for it (PINGU_THREAD_ID, sent to PINGU_REPORT_BOT, default the lead bot), or to a new lead-bot
# thread. Every attempt is logged in state/pingu/deploys.log (drained, drain-timeout-deployed,
# drain-aborted, already-deployed, deployed, ...). PINGU_DEPLOY_WAIT_MIN from before this is gone.
# The tests run with TMPDIR set to PINGU_TEST_TMPDIR (default ~/.cache/pingu-deploy-tmp), on disk, because /tmp may be
# a small RAM-backed tmpfs.
set -Eeuo pipefail

. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
pingu_load_env
ENGINE="$PINGU_ENGINE"
STATE="${PINGU_DEPLOY_STATE:-$PINGU_DATA/state/pingu}"
LAST_GOOD="$STATE/last-good-commit"
DEPLOYS="$STATE/deploys.log"
API="${PINGU_DEPLOY_API:-http://127.0.0.1:7470}"
UNIT=pingu-server.service
UNIT_DIR="${PINGU_SYSTEMD_USER_DIR:-$HOME/.config/systemd/user}"
REPORT_BOT="${PINGU_REPORT_BOT:-${PINGU_LEAD_BOT:-chief-of-staff}}"
DRAIN_MIN="${PINGU_DRAIN_MAX_MIN:-10}"
DRAIN_ACTION="${PINGU_DRAIN_TIMEOUT_ACTION:-deploy}"
POLL_SECONDS="${PINGU_DRAIN_POLL_SECONDS:-10}"
mkdir -p "$STATE"

dirty() {
  { git -C "$ENGINE" status --porcelain --untracked-files=no
    git -C "$ENGINE" status --porcelain --untracked-files=all -- server bin scripts/install-server.sh scripts/launchd
  } | awk '!seen[$0]++'
}

# Identifies exactly what gets deployed: the committed trees of server/ and bin/.
trees() {
  git -C "$ENGINE" rev-parse HEAD:server HEAD:bin | tr '\n' ' '
}

run_tests() {
  local tmp="${PINGU_TEST_TMPDIR:-$HOME/.cache/pingu-deploy-tmp}"
  mkdir -p "$tmp"
  (cd "$ENGINE/server" && TMPDIR="$tmp" node --disable-warning=ExperimentalWarning --test test/*.test.mjs) > "$STATE/deploy-tests.log" 2>&1
}

log_deploy() {
  printf '%s %s %s\n' "$(date -u +%FT%TZ)" "$1" "$2" >> "$DEPLOYS"
}

check_checkout() {
  local exec_start other work found=0
  command -v systemctl > /dev/null 2>&1 || { echo "FAILED: deploy-server.sh needs systemd --user (Linux). On macOS update the engine checkout and run: launchctl kickstart -k gui/\$(id -u)/<prefix>.pingu-server"; exit 1; }
  if [ "$(git -C "$ENGINE" rev-parse --git-dir)" != "$(git -C "$ENGINE" rev-parse --git-common-dir)" ]; then
    echo "FAILED: $ENGINE is a linked git worktree. Deploy from the main engine checkout the unit runs; merge your branch there first."
    exit 1
  fi
  exec_start=$(systemctl --user show -p ExecStart --value "$UNIT" 2>/dev/null || true)
  while IFS= read -r other; do
    [ -n "$other" ] || continue
    found=1
    [ "$other" != "$ENGINE/server/index.mjs" ] || continue
    echo "FAILED: the installed $UNIT runs $other, a different engine checkout than $ENGINE. Deploy from the checkout it runs, or reinstall the unit with scripts/install-server.sh."
    exit 1
  done < <(printf '%s\n' "$exec_start" | grep -oE '(^|[[:space:]=])/[^[:space:];]*/server/index\.mjs' | sed -E 's/^[[:space:]=]//')
  if [ "$found" = 0 ] && [ -n "$exec_start" ]; then
    work=$(systemctl --user show -p WorkingDirectory --value "$UNIT" 2>/dev/null || true)
    if [ -n "$work" ] && [ "$(realpath -m "$work")" != "$(realpath -m "$PINGU_DATA")" ]; then
      echo "FAILED: the installed $UNIT runs a relative server/index.mjs from $work, but this deploy's data dir is $PINGU_DATA. Set PINGU_DATA_DIR to the data dir the unit runs in ($work) and run again, so nothing is deployed from the wrong checkout."
      exit 1
    fi
  fi
}

schedule() {
  local changes tested force_arg=()
  check_checkout
  case "$DRAIN_ACTION" in deploy | abort) ;; *)
    echo "FAILED: PINGU_DRAIN_TIMEOUT_ACTION must be deploy or abort (got '$DRAIN_ACTION'), so nothing was deployed."
    exit 1
    ;;
  esac
  case "$DRAIN_MIN" in '' | *[!0-9]*) DRAIN_MIN=bad ;; esac
  if [ "$DRAIN_MIN" = bad ] || [ "$DRAIN_MIN" -lt 1 ] || [ "$DRAIN_MIN" -gt 169 ]; then
    echo "FAILED: PINGU_DRAIN_MAX_MIN must be a whole number of minutes from 1 to 169 (got '${PINGU_DRAIN_MAX_MIN:-}'), so nothing was deployed."
    exit 1
  fi
  changes=$(dirty)
  if [ -n "$changes" ]; then
    echo "FAILED: the engine checkout has uncommitted changes, so nothing was deployed. Commit or stash them first:"
    echo "$changes"
    exit 1
  fi
  tested=$(trees)
  if ! run_tests; then
    echo "FAILED: server tests fail, so nothing was deployed. Last lines of $STATE/deploy-tests.log:"
    tail -25 "$STATE/deploy-tests.log"
    exit 1
  fi
  [ "$FORCE" = 1 ] && force_arg=(--force)
  systemd-run --user --collect --quiet --unit "pingu-deploy-$(date +%s)" \
    --setenv=PINGU_DATA_DIR="$PINGU_DATA" --setenv=PATH="$PINGU_DATA/bin:$ENGINE/bin:$PATH" \
    --setenv=PINGU_REPORT_THREAD="${PINGU_THREAD_ID:-}" --setenv=PINGU_TESTED_TREES="$tested" \
    --setenv=PINGU_REPORT_BOT="${PINGU_REPORT_BOT:-${PINGU_BOT:-$REPORT_BOT}}" \
    --setenv=PINGU_DRAIN_MAX_MIN="$DRAIN_MIN" --setenv=PINGU_DRAIN_TIMEOUT_ACTION="$DRAIN_ACTION" \
    "$ENGINE/scripts/deploy-server.sh" --now ${force_arg[@]+"${force_arg[@]}"}
  echo "Tests pass at $(git -C "$ENGINE" rev-parse --short HEAD). Deploy scheduled: it stops new runs from starting, waits up to $DRAIN_MIN minutes for the active ones to finish ($([ "$DRAIN_ACTION" = abort ] && echo "then gives up without restarting" || echo "then restarts anyway and the interrupted runs continue by themselves")), restarts pingu-server, checks health, rolls back if needed, and reports back to this thread."
}

# Reports to the thread that asked. The journal of the pingu-deploy-* unit always gets a copy; if
# Pingu itself is down, the message also goes to state/pingu/deploy-alert for whoever checks next.
report() {
  local sent=0
  printf '%s\n' "$1" >&2
  if [ -n "${PINGU_REPORT_THREAD:-}" ]; then
    printf '%s\n' "$1" | "$ENGINE/bin/pingu-send" "$REPORT_BOT" --thread "$PINGU_REPORT_THREAD" --force > /dev/null && sent=1
  else
    printf '%s\n' "$1" | "$ENGINE/bin/pingu-send" "$REPORT_BOT" --title "Pingu server deploy" --source schedule > /dev/null && sent=1
  fi
  [ "$sent" = 1 ] || printf '%s\n%s\n' "$(date -u +%FT%TZ)" "$1" > "$STATE/deploy-alert"
  return 0
}

pause_held=0

# Starts the pause, or moves its end to now + $1 minutes. Fails if the server isn't there or has no pause endpoint.
pause_on() {
  local out
  out=$(curl -sf -m 10 -X POST -H 'content-type: application/json' \
    -d "$(printf '{"minutes":%s,"reason":"deploy %s"}' "$1" "$head")" "$API/api/pause") && [[ "$out" == *'"pausedUntil":"'* ]]
}

# Lifts the pause. Safe to call at any time and when the server isn't reachable.
resume_runs() {
  [ "$pause_held" = 1 ] || return 0
  pause_held=0
  curl -s -m 10 -X POST "$API/api/resume" > /dev/null 2>&1 || true
}

active_runs() {
  local out health main_pid
  if out=$(curl -sf -m 10 "$API/api/threads?archived=all&limit=1000"); then
    printf '%s' "$out" | python3 -I -c 'import json,sys; print("\n".join(t["id"] for t in json.load(sys.stdin) if t["status"] == "running"))'
    if health=$(curl -sf -m 10 "$API/api/health"); then
      printf '%s' "$health" | python3 -I -c 'import json,sys; print("\n".join(i for i in json.load(sys.stdin).get("activeRuns") or [] if isinstance(i, str)))' 2> /dev/null || true
    fi
    main_pid=$(systemctl --user show -p MainPID --value "$UNIT" 2> /dev/null || true)
    case "$main_pid" in '' | *[!0-9]*) main_pid=0 ;; esac
    if [ "$main_pid" -gt 0 ]; then
      ps -o pid=,comm= --ppid "$main_pid" 2> /dev/null | awk '$2 == "claude" { print "pid:" $1 }' || true
    fi
  elif systemctl --user is-active --quiet "$UNIT"; then
    echo '?'
  fi | awk 'NF && !seen[$0]++'
}

# "id (bot: title)" lines for the given thread ids (stdin: one id per line), for the report.
describe_threads() {
  local ids threads
  ids=$(cat)
  [ -n "$ids" ] || return 0
  if threads=$(curl -sf -m 10 "$API/api/threads?archived=all&limit=1000"); then
    printf '%s' "$threads" | IDS="$ids" python3 -I -c '
import json, os, sys
by_id = {t["id"]: t for t in json.load(sys.stdin)}
for i in os.environ["IDS"].split():
    t = by_id.get(i)
    if i.startswith("pid:"):
        print("- claude process %s (no thread known)" % i[4:])
    else:
        print("- %s (%s: %s)" % (i, t["bot"], t["title"]) if t else "- %s" % i)'
  else
    printf '%s\n' "$ids" | sed -e 's/^pid:\(.*\)$/claude process \1/' -e 's/^/- /'
  fi
}

# Polls every few seconds until no run is active (0), or the deadline passes (1, with the last
# active list in $active).
wait_drained() {
  while :; do
    active=$(active_runs)
    [ -z "$active" ] && return 0
    [ "$(date +%s)" -ge "$deadline" ] && return 1
    sleep "$POLL_SECONDS"
  done
}

# One look at the running server: answers /api/health and /api/bots, and the unit is active.
health_now() {
  curl -s -m 5 "$API/api/health" | grep -q '"ok":true' \
    && [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$API/api/bots")" = 200 ] \
    && systemctl --user is-active --quiet "$UNIT"
}

healthy() {
  for _ in $(seq 1 15); do
    sleep 2
    curl -s -m 5 "$API/api/health" | grep -q '"ok":true' \
      && [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$API/api/bots")" = 200 ] \
      && { sleep 10; systemctl --user is-active --quiet "$UNIT"; } && return 0
  done
  return 1
}

render_unit() {
  [ -f "$ENGINE/server/$UNIT.in" ] || return 1
  "$ENGINE/scripts/install-server.sh" --print
}

unit_current() {
  [ -f "$ENGINE/server/$UNIT.in" ] || return 0
  render_unit | cmp -s - "$UNIT_DIR/$UNIT"
}

install_unit() {
  [ -f "$ENGINE/server/$UNIT.in" ] || return 0
  local rendered
  rendered=$(mktemp)
  render_unit > "$rendered"
  cmp -s "$rendered" "$UNIT_DIR/$UNIT" && { rm -f "$rendered"; return 0; }
  if [ -f "$UNIT_DIR/$UNIT" ]; then
    cp "$UNIT_DIR/$UNIT" "$STATE/$UNIT.previous"
  else
    rm -f "$STATE/$UNIT.previous"
  fi
  install -D -m 644 "$rendered" "$UNIT_DIR/$UNIT"
  rm -f "$rendered"
  systemctl --user daemon-reload
  unit_note=" (systemd unit updated)"
}

restore_unit() {
  [ -n "$unit_note" ] && [ -f "$STATE/$UNIT.previous" ] || return 0
  install -m 644 "$STATE/$UNIT.previous" "$UNIT_DIR/$UNIT" || true
  systemctl --user daemon-reload || true
}

# A crash loop hits the unit's start limit, after which a plain restart is refused.
restart() {
  systemctl --user reset-failed "$UNIT" 2>/dev/null || true
  systemctl --user restart "$UNIT" || true
}

# The checkout may have changed since the tests ran: deploy only committed code that passed them.
# Reports and exits (lifting the pause) when it can't.
verify_checkout() {
  local changes sha
  sha=$(git -C "$ENGINE" rev-parse --short HEAD)
  changes=$(dirty)
  if [ -n "$changes" ]; then
    resume_runs
    log_deploy "$sha" "refused-dirty"
    report "FAILED: Pingu server deploy stopped: the engine checkout has uncommitted changes. Nothing was restarted. Changes:
$changes"
    exit 1
  fi
  if [ "$(trees)" != "${PINGU_TESTED_TREES:-}" ]; then
    if ! run_tests; then
      resume_runs
      log_deploy "$sha" "refused-tests"
      report "FAILED: Pingu server deploy stopped: server/ changed after the tests ran and the new commit's tests fail. Nothing was restarted. Last lines of the test log:
$(tail -25 "$STATE/deploy-tests.log")"
      exit 1
    fi
    PINGU_TESTED_TREES=$(trees)
  fi
}

deploy_now() {
  exec 9>"$STATE/deploy.lock"
  flock 9
  local head good changes journal committed pause_ok interrupted_note
  head=$(git -C "$ENGINE" rev-parse --short HEAD)
  unit_note=""
  drain_note=""
  interrupted_note=""
  active=""
  good=$(cat "$LAST_GOOD" 2>/dev/null || true)
  # Any error, or any exit before the restart, gives the server its runs back.
  trap '[ "$BASHPID" = "$$" ] && { resume_runs; report "FAILED: the Pingu server deploy script stopped with an error at line $LINENO. Check journalctl --user -u pingu-deploy-* and systemctl --user status pingu-server."; }' ERR
  trap '[ "$BASHPID" != "$$" ] || resume_runs' EXIT

  # The same commit asked for twice (two bots deploying the same merge): nothing to do if it is already running fine.
  if [ "$FORCE" != 1 ] && [ -n "$good" ] && [ "$head" = "$good" ] && [ -z "$(dirty)" ] && unit_current && health_now; then
    log_deploy "$head" "already-deployed"
    report "Pingu server is already running $head and is healthy, so this deploy did nothing (deploy-server.sh --force deploys anyway)."
    exit 0
  fi

  verify_checkout

  # Stop new runs from starting; the ones in flight carry on. A server that isn't there, or that is
  # too old to pause, has nothing to hold: it is restarted once nothing is running (or at the cap).
  deadline=$(( $(date +%s) + DRAIN_MIN * 60 ))
  pause_held=1 # before the request: if it times out on our side but took effect, it still gets released
  pause_ok=0
  if pause_on $(( DRAIN_MIN + 2 )); then
    pause_ok=1
  else
    drain_note="(The running server could not be paused, so new runs were not held back.)"
  fi

  if wait_drained; then
    log_deploy "$head" "drained"
  elif [ "$DRAIN_ACTION" = abort ]; then
    resume_runs
    log_deploy "$head" "drain-aborted"
    report "FAILED: Pingu server deploy gave up: $DRAIN_MIN minutes after pausing new runs these runs were still active, so nothing was restarted and the pause is lifted. Run deploy-server.sh again later, or set PINGU_DRAIN_TIMEOUT_ACTION=deploy to restart anyway. Still active:
$(printf '%s\n' "$active" | describe_threads)"
    exit 1
  else
    log_deploy "$head" "drain-timeout-deployed"
    drain_note="${drain_note:+$drain_note
}The drain timed out after $DRAIN_MIN minutes, so the restart interrupts the runs listed below (the new server continues them automatically with a note that it restarted; a thread whose continuation is interrupted again is left failed)."
  fi

  # Keep the pause on while the checks run again (the checkout may have changed while draining), and record
  # the commit that is really deployed, which may not be the one the script started with.
  [ "$pause_ok" = 1 ] && { pause_on 10 || true; }
  verify_checkout
  head=$(git -C "$ENGINE" rev-parse --short HEAD)
  # Whatever is still running now is cut off by the restart (after a timeout, or a run that started meanwhile).
  active=$(active_runs)
  if [ -n "$active" ]; then
    interrupted_note="Interrupted by the restart:
$(printf '%s\n' "$active" | describe_threads)"
  fi
  install_unit
  restart
  resume_runs # a fresh server isn't paused; this only matters if the restart didn't take and the old one is still up
  if healthy; then
    echo "$head" > "$LAST_GOOD"
    log_deploy "$head" "deployed"
    report "Pingu server deployed at $head${good:+ (previous good: $good)}${unit_note} and healthy.${drain_note:+
$drain_note}${interrupted_note:+
$interrupted_note}"
    exit 0
  fi

  journal=$(journalctl --user -u "$UNIT" -n 30 --no-pager -o cat 2>/dev/null | tail -30 || true)
  if [ -z "$good" ] && [ -n "$unit_note" ] && [ -f "$STATE/$UNIT.previous" ]; then
    restore_unit
    restart
    if healthy; then
      log_deploy "$head" "rolled-back-to-previous-unit"
      report "FAILED: Pingu server at $head failed its health check, so it was rolled back to the previous systemd unit (no last good commit) and is healthy again. Recent log from the failed start:
$journal${interrupted_note:+
$interrupted_note}"
    else
      log_deploy "$head" "previous-unit-unhealthy"
      report "FAILED: Pingu server at $head failed its health check, and the rollback to the previous systemd unit (no last good commit) is unhealthy too. Fix it now. Recent log:
$journal"
    fi
    exit 1
  fi
  if [ -z "$good" ]; then
    log_deploy "$head" "unhealthy-no-rollback"
    report "FAILED: Pingu server at $head failed its health check after restart, and there's no last good commit to roll back to. Fix it now. Recent log:
$journal"
    exit 1
  fi

  changes=$(dirty)
  if [ -n "$changes" ]; then
    log_deploy "$head" "unhealthy-rollback-blocked"
    report "FAILED: Pingu server at $head failed its health check, and I didn't roll back because the engine checkout now has uncommitted changes. Pingu needs fixing now. Changes:
$changes
Recent log:
$journal"
    exit 1
  fi
  # Only committed code is replaced; files added since $good go too.
  git -C "$ENGINE" restore --source="$good" --staged --worktree -- server bin
  restore_unit
  install_unit
  restart
  if healthy; then
    committed="committed"
    git -C "$ENGINE" commit -q --no-verify -m "Roll back the Pingu server to $good: $head failed its health check" -- server bin \
      || committed="NOT committed: git commit failed, so server/ and bin/ are restored but uncommitted"
    log_deploy "$head" "rolled-back-to-$good"
    report "FAILED: Pingu server at $head failed its health check, so it was rolled back to $good ($committed) and is healthy again. Recent log from the failed start:
$journal${interrupted_note:+
$interrupted_note}"
  else
    log_deploy "$head" "rollback-unhealthy"
    report "FAILED: Pingu server at $head failed its health check, and the rollback to $good is unhealthy too. Pingu needs fixing now. Recent log:
$journal"
  fi
  exit 1
}

# Everything runs from functions, so editing this file mid-deploy can't change what bash executes.
NOW=0
FORCE=0
for arg in "$@"; do
  case "$arg" in
    --now) NOW=1 ;;
    --force) FORCE=1 ;;
    *)
      echo "usage: deploy-server.sh [--force]  (--now is the scheduled part)" >&2
      exit 2
      ;;
  esac
done
if [ "$NOW" = 1 ]; then deploy_now; else schedule; fi
exit
