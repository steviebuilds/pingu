#!/usr/bin/env bash
# Tests scripts/run-scheduled.sh option parsing against a stub pingu-send, in a throwaway copy of
# the repo layout. Also runs every prompt routine in the real schedules.json through it, so a bad
# model or effort there fails here instead of at 00:30 UTC. No network, no real state.
# Usage: scripts/test-run-scheduled.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
fails=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /'; fails=$((fails + 1)); }
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "$(diff <(printf '%s\n' "$2") <(printf '%s\n' "$3"))"; fi; }

mkdir -p "$ROOT/scripts/lib" "$ROOT/bin" "$ROOT/home"
cp "$HERE/run-scheduled.sh" "$HERE/record-routine.sh" "$ROOT/scripts/"
cp "$HERE/lib/paths.sh" "$ROOT/scripts/lib/"
: > "$ROOT/pingu.env"
# Stub pingu-send: logs its arguments one per line after the bot, and rejects what the server would
# (effort outside the server's list, a model with a newline). Prints a thread id.
cat > "$ROOT/bin/pingu-send" <<'EOF'
#!/usr/bin/env bash
cat > /dev/null
printf '%s\n' "$@" > "$ROOT/args"
prev=""
for a in "$@"; do
  case "$prev" in
    --effort) case "$a" in low|medium|high|xhigh|max) ;; *) echo "pingu-send: bad effort [$a]" >&2; exit 1 ;; esac ;;
    --model) [[ "$a" =~ ^[a-z0-9.-]+$ ]] || { echo "pingu-send: bad model [$a]" >&2; exit 1; } ;;
  esac
  prev="$a"
done
echo thr_test
EOF
chmod +x "$ROOT/bin/pingu-send"
export ROOT

# run <id>: runs the copied run-scheduled.sh; prints the flags it passed after --source schedule.
run() {
  rm -f "$ROOT/args"
  HOME="$ROOT/home" PINGU_TZ=UTC PINGU_DATA_DIR="$ROOT" bash "$ROOT/scripts/run-scheduled.sh" "$1" 2>&1 || echo "EXIT $?"
  [ -f "$ROOT/args" ] && sed -n '/^schedule$/,$p' "$ROOT/args" | tail -n +2 | paste -sd' ' -
}

cat > "$ROOT/schedules.json" <<'EOF'
{
  "plain": {"bot": "chief-of-staff", "title": "Plain", "prompt": "Do it."},
  "nulls": {"bot": "chief-of-staff", "title": "Nulls", "prompt": "Do it.", "model": null, "effort": null},
  "both": {"bot": "example-lead", "title": "Both", "prompt": "Do it.", "model": "sonnet", "effort": "high"},
  "brief": {"bot": "chief-of-staff", "title": "Brief", "prompt": "Do it."}
}
EOF
echo "== option parsing =="
same "missing model and effort: medium effort, no model" "--effort medium" "$(run plain)"
same "null model and effort: same as missing" "--effort medium" "$(run nulls)"
same "model and effort passed through" "--effort high --model sonnet" "$(run both)"
same "routine recorded" "thr_test" "$(jq -r .threadId "$ROOT/state/routines/plain.json")"
run plain > /dev/null
same "thread tagged with its routine (--routine <id>)" "--routine plain" "$(sed -n '/^--routine$/,+1p' "$ROOT/args" | paste -sd' ' -)"
same "--routine comes before --source" "yes" "$(awk '/^--routine$/{r=NR} /^--source$/{s=NR} END{print (r && s && r<s) ? "yes" : "no"}' "$ROOT/args")"

echo "== away file =="
same "brief runs when nobody is away" "--effort medium" "$(run brief)"
touch "$ROOT/away"
same "brief skipped while PINGU_AWAY_FILE exists" "" "$(PINGU_AWAY_FILE="$ROOT/away" run brief)"
rm -f "$ROOT/away"
touch "$ROOT/home/.pingu-away"
same "default away file is ~/.pingu-away" "" "$(run brief)"
rm -f "$ROOT/home/.pingu-away"
touch "$ROOT/home/.gone"
same "a leading ~ in PINGU_AWAY_FILE is expanded" "" "$(PINGU_AWAY_FILE='~/.gone' run brief)"
same "a leading \$HOME in PINGU_AWAY_FILE is expanded" "" "$(PINGU_AWAY_FILE='$HOME/.gone' run brief)"
same "other routines run while away" "--effort medium" "$(PINGU_AWAY_FILE="$ROOT/home/.gone" run plain)"
rm -f "$ROOT/home/.gone"

echo "== every prompt routine in schedules.json =="
cp "$HERE/../examples/instance/schedules.json" "$ROOT/schedules.json"
same "schedules.json: deliver is absent or \"list\"" "" "$(jq -r 'to_entries[] | select(.key | startswith("_") | not) | select(.value.deliver != null and .value.deliver != "list") | .key' "$ROOT/schedules.json")"
same "schedules.json: brief delivers to the list" "brief" "$(jq -r '[to_entries[] | select(.value | type == "object") | select(.value.deliver == "list") | .key] | sort | join(" ")' "$ROOT/schedules.json")"
for id in $(jq -r 'to_entries[] | select(.key | test("^[a-z0-9-]+$")) | select(.value.script == null) | .key' "$ROOT/schedules.json"); do
  out=$(run "$id")
  if [[ "$out" =~ ^--effort\ (low|medium|high|xhigh|max)(\ --model\ [a-z0-9.-]+)?$ ]]; then pass "$id: $out"; else fail "$id" "$out"; fi
done

echo
if [ "$fails" -eq 0 ]; then echo "ALL PASSED"; else echo "$fails FAILED"; exit 1; fi
