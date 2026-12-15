#!/usr/bin/env bash
# Model-free resource watcher for the Pingu host (named by PINGU_HOST_NAME). Safe to run every 10-15 minutes; finishes in seconds.
# Reads MemAvailable and the Pingu server unit's cgroup headroom (the lower of the two counts), /proc/pressure/memory, swap, disk free and the top processes by RSS. Linux only.
# Fixes only what docs/OPERATIONS.md approves without asking: it restarts the optional local search
# service (QMD_UNIT, default qmd-mcp.service; skipped when that unit does not exist), and nothing else, when
#   - it is idle with RSS above QMD_IDLE_MAX_MB on two checks in a row, or
#   - its cgroup memory is above QMD_HARD_MAX_MB even while busy, or
#   - memory is tight (MemAvailable below MIN_AVAIL_MB or sustained pressure) and it is the
#     largest process and above QMD_TIGHT_MIN_MB, or
#   - it has been busy for STUCK_RUNS checks in a row (a stuck query).
# Restarts are at most one per QMD_COOLDOWN_MIN minutes unless MemAvailable is critical.
# When it can't fix things (sustained pressure, low memory caused by something else, disk nearly
# full) it escalates: starts at most one lead-bot thread per hour, pointed at docs/OPERATIONS.md,
# or, when it can't start one (rate limit, the away file exists and not critical, pingu-send failed),
# appends a short note to state/heartbeat/pending.md for the next heartbeat to deliver.
# It also watches the heartbeat's pulse (state/heartbeat/.completed): over 2 h old wakes the lead
# bot urgently every hour until the heartbeat completes again.
# Runs host-cleanup.sh once a day, and hourly while disk free is below CLEANUP_BELOW_GB or a tmpfs /tmp
# holds more than TMP_CLEANUP_ABOVE_MB (that /tmp is RAM: 5 GB of scratch there got the boards OOM-killed, 10 Dec 2026).
# WATCH_REMOTES ("Name=ssh-target ...") also reads each listed machine over ssh every run, report-only: low memory,
# sustained pressure, swap and disk raise the same escalation, named by machine; the same problems repeat at most
# every REMOTE_REPEAT_MIN minutes; an unreachable machine alerts once per outage, after two failed checks.
# Logs one line per action to state/host-watch/log (bounded). Prints nothing when all is well.
# Usage: host-watch.sh [--dry-run]
#   --dry-run prints the status and what it would do; restarts nothing, writes nothing, sends nothing.
# Overridable (env): QMD_IDLE_MAX_MB QMD_HARD_MAX_MB QMD_TIGHT_MIN_MB MIN_AVAIL_MB CRIT_AVAIL_MB
#   PSI_FULL_AVG60 PSI_FULL_AVG300 MIN_DISK_FREE_GB CLEANUP_BELOW_GB TMP_CLEANUP_ABOVE_MB MAX_SWAP_PCT STUCK_RUNS QMD_BUSY_PCT
#   QMD_COOLDOWN_MIN HOST_WATCH_STATE HEARTBEAT_PENDING PINGU_SEND QMD_UNIT HEARTBEAT_PULSE HEARTBEAT_STALE_MIN
#   WATCH_REMOTES REMOTE_MIN_DISK_FREE_GB REMOTE_REPEAT_MIN
set -uo pipefail

. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
pingu_load_env
. "$PINGU_ENGINE/scripts/lib/mem-headroom.sh"
HOST_NAME="${PINGU_HOST_NAME:-$(hostname)}"
OWNER_NAME="${PINGU_OWNER_NAME:-the owner}"
LEAD_BOT="${PINGU_LEAD_BOT:-chief-of-staff}"
AWAY_FILE="${PINGU_AWAY_FILE:-$HOME/.pingu-away}"
AWAY_FILE="${AWAY_FILE/#\~/$HOME}"; AWAY_FILE="${AWAY_FILE/#\$HOME/$HOME}"; AWAY_FILE="${AWAY_FILE/#\${HOME\}/$HOME}"
STATE="${HOST_WATCH_STATE:-$PINGU_DATA/state/host-watch}"
HEARTBEAT_PENDING="${HEARTBEAT_PENDING:-$PINGU_DATA/state/heartbeat/pending.md}"
PINGU_SEND="${PINGU_SEND:-$PINGU_ENGINE/bin/pingu-send}"
# Threads started from here are tagged with this routine (bin/pingu-send reads PINGU_ROUTINE), so they sit in Routines until promoted.
export PINGU_ROUTINE=host-watch
# shellcheck source=lib/routine-model.sh
. "$PINGU_ENGINE/scripts/lib/routine-model.sh"
QMD_UNIT="${QMD_UNIT:-qmd-mcp.service}"

QMD_IDLE_MAX_MB="${QMD_IDLE_MAX_MB:-1500}"    # RSS; idle qmd after its model unload is ~100-1000 MB
QMD_HARD_MAX_MB="${QMD_HARD_MAX_MB:-3600}"    # cgroup memory; MemoryHigh=4G throttles at 4096 MB
QMD_TIGHT_MIN_MB="${QMD_TIGHT_MIN_MB:-800}"   # under tight memory, restart qmd if it's the biggest and above this
MIN_AVAIL_MB="${MIN_AVAIL_MB:-2048}"
CRIT_AVAIL_MB="${CRIT_AVAIL_MB:-1024}"
PSI_FULL_AVG60="${PSI_FULL_AVG60:-25}"        # % of time all tasks stalled on memory, 1-min average
PSI_FULL_AVG300="${PSI_FULL_AVG300:-15}"      # same, 5-min average (sustained)
MIN_DISK_FREE_GB="${MIN_DISK_FREE_GB:-15}"
CLEANUP_BELOW_GB="${CLEANUP_BELOW_GB:-25}"
TMP_CLEANUP_ABOVE_MB="${TMP_CLEANUP_ABOVE_MB:-2048}"
MAX_SWAP_PCT="${MAX_SWAP_PCT:-80}"
STUCK_RUNS="${STUCK_RUNS:-4}"                 # 4 x 15 min = an hour of continuous work
QMD_BUSY_PCT="${QMD_BUSY_PCT:-50}"            # CPU % of one core over a 3 s sample
QMD_COOLDOWN_MIN="${QMD_COOLDOWN_MIN:-30}"
ESCALATE_EVERY_MIN=60
WATCH_REMOTES="${WATCH_REMOTES:-}"
REMOTE_MIN_DISK_FREE_GB="${REMOTE_MIN_DISK_FREE_GB:-$MIN_DISK_FREE_GB}"
REMOTE_REPEAT_MIN="${REMOTE_REPEAT_MIN:-360}"

DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1
if [ "$DRY" = 0 ]; then
  mkdir -p "$STATE"
  exec 9>"$STATE/.lock"
  flock -n 9 || exit 0
fi

now=$(date +%s)
stamp() { date -u '+%Y-%m-%dT%H:%MZ'; }
get() { cat "$STATE/$1" 2>/dev/null || echo "${2:-}"; }
put() { [ "$DRY" = 1 ] || echo "$2" > "$STATE/$1"; }
log() {
  if [ "$DRY" = 1 ]; then echo "would log: $*"; return; fi
  echo "$(stamp) $*" >> "$STATE/log"
  if [ "$(wc -l < "$STATE/log")" -gt 1000 ]; then
    tail -n 500 "$STATE/log" > "$STATE/log.tmp" && mv "$STATE/log.tmp" "$STATE/log"
  fi
}

# --- Read the machine ---------------------------------------------------------
host_avail_mb=$(awk '/^MemAvailable/ { printf "%d", $2 / 1024 }' /proc/meminfo)
cg_headroom_mb=$(pingu_cgroup_headroom_mb)
avail_mb=$host_avail_mb
[ -n "$cg_headroom_mb" ] && [ "$cg_headroom_mb" -lt "$avail_mb" ] && avail_mb=$cg_headroom_mb
total_mb=$(awk '/^MemTotal/ { printf "%d", $2 / 1024 }' /proc/meminfo)
read -r swap_total_mb swap_free_mb < <(awk '/^SwapTotal/ {t=$2} /^SwapFree/ {f=$2} END {printf "%d %d\n", t/1024, f/1024}' /proc/meminfo)
swap_pct=0; [ "$swap_total_mb" -gt 0 ] && swap_pct=$(( (swap_total_mb - swap_free_mb) * 100 / swap_total_mb ))
read -r psi60 psi300 < <(awk '/^full/ { split($3, a, "="); split($4, b, "="); printf "%d %d\n", a[2], b[2] }' /proc/pressure/memory 2>/dev/null || echo "0 0")
disk_free_gb=$(df -BG --output=avail / | awk 'NR==2 { gsub("G", ""); print $1 }')
tmp_used_mb=0
[ "$(stat -f -c %T /tmp 2>/dev/null)" = tmpfs ] && tmp_used_mb=$(df -BM --output=used /tmp | awk 'NR==2 { gsub("M", ""); print $1 }')
if [ "$DRY" = 0 ]; then
  last_cleanup=$(get last-cleanup 0)
  if [ $(( now - last_cleanup )) -ge 86400 ] || { { [ "${disk_free_gb:-999}" -lt "$CLEANUP_BELOW_GB" ] || [ "${tmp_used_mb:-0}" -gt "$TMP_CLEANUP_ABOVE_MB" ]; } && [ $(( now - last_cleanup )) -ge 3600 ]; }; then
    put last-cleanup "$now"
    setsid "$PINGU_ENGINE/scripts/host-cleanup.sh" >> "$STATE/log" 2>&1 9>&- < /dev/null &
  fi
fi
top=$(ps -eo pid=,rss=,args= --sort=-rss | head -5 | awk '{ pid=$1; rss=$2; $1=""; $2=""; sub(/^ +/, ""); printf "%d MB %.70s (pid %s)\n", rss/1024, $0, pid }')
top_pid=$(ps -eo pid=,rss= --sort=-rss | awk 'NR==1 { print $1 }')

# qmd: the node process inside the unit's cgroup with the largest RSS (the unit starts a launcher
# that execs a child node process; MainPID is the launcher).
qmd_pid=""; qmd_mb=0; qmd_cg_mb=0; qmd_cpu=0
cg=$(systemctl --user show -p ControlGroup --value "$QMD_UNIT" 2>/dev/null)
if [ -n "$cg" ] && [ -r "/sys/fs/cgroup$cg/cgroup.procs" ]; then
  qmd_pid=$(xargs -r ps -o pid=,rss= -p < "/sys/fs/cgroup$cg/cgroup.procs" 2>/dev/null | sort -k2 -n | tail -1 | awk '{ print $1 }')
  qmd_cg_mb=$(( $(cat "/sys/fs/cgroup$cg/memory.current" 2>/dev/null || echo 0) / 1048576 ))
fi
if [ -n "$qmd_pid" ] && [ -r "/proc/$qmd_pid/stat" ]; then
  qmd_mb=$(awk '/^VmRSS/ { printf "%d", $2 / 1024 }' "/proc/$qmd_pid/status")
  ticks() { awk '{ print $14 + $15 }' "/proc/$qmd_pid/stat" 2>/dev/null || echo 0; }
  t1=$(ticks); sleep 3; t2=$(ticks)
  qmd_cpu=$(( (t2 - t1) * 100 / ($(getconf CLK_TCK) * 3) ))
fi
qmd_busy=0; [ "$qmd_cpu" -ge "$QMD_BUSY_PCT" ] && qmd_busy=1

# --- Decide -------------------------------------------------------------------
tight=0; why_tight=""
[ "$avail_mb" -lt "$MIN_AVAIL_MB" ] && { tight=1; why_tight+="only ${avail_mb} MB available; "; }
[ "$psi60" -ge "$PSI_FULL_AVG60" ] && { tight=1; why_tight+="memory pressure ${psi60}% (1-min); "; }
[ "$psi300" -ge "$PSI_FULL_AVG300" ] && { tight=1; why_tight+="memory pressure ${psi300}% (5-min); "; }
critical=0; [ "$avail_mb" -lt "$CRIT_AVAIL_MB" ] && critical=1

busy_runs=$(get qmd-busy-runs 0)
if [ "$qmd_busy" = 1 ]; then busy_runs=$((busy_runs + 1)); else busy_runs=0; fi
put qmd-busy-runs "$busy_runs"
# "Idle but big" must hold on two checks in a row: a 3 s CPU sample can miss a query that is
# loading models (I/O-bound), and qmd unloads its models 5 minutes after the last query anyway.
high_idle_runs=$(get qmd-high-idle-runs 0)
if [ "$qmd_busy" = 0 ] && [ "$qmd_mb" -gt "$QMD_IDLE_MAX_MB" ]; then high_idle_runs=$((high_idle_runs + 1)); else high_idle_runs=0; fi
put qmd-high-idle-runs "$high_idle_runs"

restart_why=""
if [ -n "$qmd_pid" ]; then
  if [ "$high_idle_runs" -ge 2 ]; then
    restart_why="qmd idle at ${qmd_mb} MB on ${high_idle_runs} checks in a row (limit ${QMD_IDLE_MAX_MB} MB when idle)"
  elif [ "$qmd_cg_mb" -gt "$QMD_HARD_MAX_MB" ]; then
    restart_why="qmd cgroup at ${qmd_cg_mb} MB (hard limit ${QMD_HARD_MAX_MB} MB), RSS ${qmd_mb} MB, cpu ${qmd_cpu}%"
  elif [ "$tight" = 1 ] && [ "$top_pid" = "$qmd_pid" ] && [ "$qmd_mb" -gt "$QMD_TIGHT_MIN_MB" ]; then
    restart_why="memory tight (${why_tight%; }) and qmd is the largest process at ${qmd_mb} MB"
  elif [ "$busy_runs" -ge "$STUCK_RUNS" ]; then
    restart_why="qmd busy for ${busy_runs} checks in a row (stuck query), cpu ${qmd_cpu}%, ${qmd_mb} MB"
  fi
fi

if [ "$DRY" = 1 ]; then
  echo "${HOST_NAME}: ${avail_mb}/${total_mb} MB available (host ${host_avail_mb} MB, pingu-server cgroup headroom ${cg_headroom_mb:-no limit} MB), pressure full avg60=${psi60}% avg300=${psi300}%, swap ${swap_pct}% of ${swap_total_mb} MB, disk ${disk_free_gb} GB free, tmpfs /tmp ${tmp_used_mb} MB used"
  echo "qmd: pid ${qmd_pid:-none}, RSS ${qmd_mb} MB, cgroup ${qmd_cg_mb} MB, cpu ${qmd_cpu}% ($([ "$qmd_busy" = 1 ] && echo busy || echo idle); busy runs ${busy_runs}, big-idle runs ${high_idle_runs})"
  echo "limits: idle RSS ${QMD_IDLE_MAX_MB} MB (2 checks), hard cgroup ${QMD_HARD_MAX_MB} MB, tight-min ${QMD_TIGHT_MIN_MB} MB, min avail ${MIN_AVAIL_MB} MB"
  echo "top by RSS:"; echo "$top" | sed 's/^/  /'
fi

restarted=0
if [ -n "$restart_why" ]; then
  last=$(get qmd-last-restart 0)
  if [ $(( now - last )) -lt $(( QMD_COOLDOWN_MIN * 60 )) ] && [ "$critical" = 0 ]; then
    [ "$DRY" = 1 ] && echo "would skip qmd restart (cooldown): $restart_why"
  elif [ "$DRY" = 1 ]; then
    echo "would restart $QMD_UNIT: $restart_why"
    restarted=1
  else
    before=$avail_mb
    if systemctl --user restart "$QMD_UNIT"; then
      put qmd-last-restart "$now"; put qmd-busy-runs 0; put qmd-high-idle-runs 0
      sleep 5
      after=$(pingu_headroom_mb)
      log "restarted $QMD_UNIT: $restart_why; available ${before} -> ${after} MB"
      avail_mb=$after; restarted=1
      [ "$avail_mb" -ge "$CRIT_AVAIL_MB" ] && critical=0
    else
      log "FAILED to restart $QMD_UNIT ($restart_why)"
    fi
  fi
fi

# --- Heartbeat pulse -----------------------------------------
# The hourly heartbeat writes state/heartbeat/.completed when it finishes. While that is more than
# HEARTBEAT_STALE_MIN minutes old nobody is raising customer alarms, so wake the lead bot
# urgently at once and again every hour, quiet hours and away mode included; when the heartbeat
# completes again, leave one quiet line for it. Nothing happens before the first pulse exists.
HB_PULSE="${HEARTBEAT_PULSE:-$PINGU_DATA/state/heartbeat/.completed}"
HEARTBEAT_STALE_MIN="${HEARTBEAT_STALE_MIN:-120}"
pulse=$(cat "$HB_PULSE" 2>/dev/null)
if [[ "$pulse" =~ ^[0-9]+$ ]]; then
  hb_age_min=$(( (now - pulse) / 60 ))
  hb_alarm=$(get heartbeat-alarm 0)   # when the last alarm went out; 0 while none is open
  if [ "$hb_age_min" -ge "$HEARTBEAT_STALE_MIN" ]; then
    if [ $(( now - hb_alarm )) -ge 3600 ]; then
      hb_title="🚨 HEARTBEAT STOPPED: CUSTOMER ALARMS ARE OFF"
      hb_note="The hourly heartbeat last completed $(( hb_age_min / 60 )) h $(( hb_age_min % 60 )) min ago ($(date -u -d "@$pulse" '+%a %d %b %H:%M UTC')), so customer-breakage alarms, site checks and comms aren't being raised."
      if [ "$DRY" = 1 ]; then
        echo "would start a lead-bot thread \"$hb_title\": $hb_note"
      elif printf '%s\n\n%s host-watch (model-free, every 15 min) found this. Find out why: systemctl --user status ${PINGU_UNIT_PREFIX:-pingu}-heartbeat.timer ${PINGU_UNIT_PREFIX:-pingu}-heartbeat.service, journalctl --user -u ${PINGU_UNIT_PREFIX:-pingu}-heartbeat.service -n 50, and whether something holds state/heartbeat/.lock (fuser). Fix it if you can, or ask the Pingu lead to. Your reply opens with the title in capitals and ends with a line containing only NEEDS_OWNER; this repeats every hour until the heartbeat completes again.\n' "$hb_title" "$hb_note" \
          | "$PINGU_SEND" "$LEAD_BOT" --title "$hb_title" --source schedule > /dev/null 2>>"$STATE/log"; then
        put heartbeat-alarm "$now"
        log "heartbeat stale (${hb_age_min} min): alarmed the lead bot"
      else
        log "heartbeat stale (${hb_age_min} min) and pingu-send failed: nobody has been told"
      fi
    fi
  elif [ "$hb_alarm" != 0 ]; then
    if [ "$DRY" = 1 ]; then echo "would note that the heartbeat is running again"
    else
      put heartbeat-alarm 0
      mkdir -p "$(dirname "$HEARTBEAT_PENDING")"
      printf '## %s\n- Fixed: the heartbeat is completing again (last at %s); customer alarms are back on.\n\n' "$(stamp)" "$(date -u -d "@$pulse" '+%H:%M UTC')" >> "$HEARTBEAT_PENDING"
      log "heartbeat running again"
    fi
  fi
fi

# --- Escalate what a qmd restart can't fix ------------------------------------
problems=()
low_runs=$(get low-runs 0)
if [ "$avail_mb" -lt "$MIN_AVAIL_MB" ] && [ "$restarted" = 0 ]; then low_runs=$((low_runs + 1)); else low_runs=0; fi
put low-runs "$low_runs"
psi_runs=$(get psi-runs 0)
if [ "$psi300" -ge "$PSI_FULL_AVG300" ]; then psi_runs=$((psi_runs + 1)); else psi_runs=0; fi
put psi-runs "$psi_runs"

# Low memory that qmd isn't causing: escalate at once if critical, else after two checks in a row.
if [ "$low_runs" -ge 2 ] || { [ "$critical" = 1 ] && [ "$restarted" = 0 ]; }; then
  problems+=("${HOST_NAME}: only ${avail_mb} MB available (host ${host_avail_mb} MB of ${total_mb} MB, pingu-server cgroup headroom ${cg_headroom_mb:-no limit} MB; qmd is at ${qmd_mb} MB)")
fi
# Sustained pressure across two checks, unless this run just restarted qmd to relieve it.
[ "$psi_runs" -ge 2 ] && [ "$restarted" = 0 ] && problems+=("${HOST_NAME}: memory pressure sustained: full avg300=${psi300}% for ${psi_runs} checks")
[ "${disk_free_gb:-999}" -lt "$MIN_DISK_FREE_GB" ] && problems+=("${HOST_NAME}: disk nearly full: ${disk_free_gb} GB free on /")
[ "$swap_total_mb" -gt 0 ] && [ "$swap_pct" -ge "$MAX_SWAP_PCT" ] && problems+=("${HOST_NAME}: swap ${swap_pct}% used")
alert_hosts=(); [ ${#problems[@]} -gt 0 ] && alert_hosts+=("$HOST_NAME")
note_local="host-watch can only restart the search service on ${HOST_NAME} and that isn't enough. Top by RSS on ${HOST_NAME}: $(echo "$top" | paste -sd ';' - | sed 's/;/; /g')."
note_remote=""
urgent=0; [ ${#problems[@]} -gt 0 ] && { [ "$critical" = 1 ] || [ "$psi60" -ge 40 ] || [ "${disk_free_gb:-999}" -lt 3 ]; } && urgent=1

# --- Remote machines (report-only) --------------------------------------------
# One short ssh per machine; the probe prints "mem", "psi", "disk" and "top" lines. Nothing is changed there.
remote_probe() {
  timeout 15 ssh -o BatchMode=yes -o ConnectTimeout=5 "$1" bash -s 2>&1 <<'PROBE'
awk '/^MemTotal/ {t=$2} /^MemAvailable/ {a=$2} /^SwapTotal/ {st=$2} /^SwapFree/ {sf=$2} END {printf "mem %d %d %d %d\n", a/1024, t/1024, st/1024, sf/1024}' /proc/meminfo
awk '/^full/ { split($3, a, "="); split($4, b, "="); printf "psi %d %d\n", a[2], b[2] }' /proc/pressure/memory 2>/dev/null || echo "psi 0 0"
df -BG --output=avail / | awk 'NR==2 { gsub("G", ""); print "disk", $1 }'
ps -eo pid=,rss=,args= --sort=-rss | head -5 | awk '{ pid=$1; rss=$2; $1=""; $2=""; sub(/^ +/, ""); printf "top %d MB %.70s (pid %s)\n", rss/1024, $0, pid }'
PROBE
}
for entry in $WATCH_REMOTES; do
  rname="${entry%%=*}"; rtarget="${entry#*=}"; rkey="remote-$(printf '%s' "$rname" | tr -c 'A-Za-z0-9_-' '_')"
  out=$(remote_probe "$rtarget")
  read -r _ r_avail r_total r_swt r_swf < <(grep -m1 '^mem ' <<< "$out")
  fail_runs=$(get "$rkey-fail-runs" 0)
  if ! [[ "${r_avail:-}" =~ ^[0-9]+$ ]]; then
    fail_runs=$((fail_runs + 1)); put "$rkey-fail-runs" "$fail_runs"
    err=$(tail -1 <<< "$out" | cut -c1-120)
    [ "$DRY" = 1 ] && echo "${rname}: unreachable over ssh ($rtarget): ${err:-no output} (failed checks: ${fail_runs})"
    if [ "$fail_runs" -ge 2 ] && [ "$(get "$rkey-down" 0)" = 0 ]; then
      problems+=("${rname}: unreachable over ssh ($rtarget) for ${fail_runs} checks: ${err:-no output}")
      alert_hosts+=("$rname"); put "$rkey-down" "$now"
      log "${rname} unreachable over ssh for ${fail_runs} checks"
    fi
    continue
  fi
  put "$rkey-fail-runs" 0
  if [ "$(get "$rkey-down" 0)" != 0 ]; then
    if [ "$DRY" = 1 ]; then echo "would note that ${rname} is reachable again"
    else
      put "$rkey-down" 0
      mkdir -p "$(dirname "$HEARTBEAT_PENDING")"
      printf '## %s\n- Fixed: %s is reachable over ssh again.\n\n' "$(stamp)" "$rname" >> "$HEARTBEAT_PENDING"
      log "${rname} reachable again"
    fi
  fi
  read -r _ r_psi60 r_psi300 < <(grep -m1 '^psi ' <<< "$out")
  r_disk=$(grep -m1 '^disk ' <<< "$out" | awk '{ print $2 }')
  r_top=$(grep '^top ' <<< "$out" | cut -c5-)
  r_swap_pct=0; [ "${r_swt:-0}" -gt 0 ] && r_swap_pct=$(( (r_swt - r_swf) * 100 / r_swt ))
  if [ "$DRY" = 1 ]; then
    echo "${rname}: ${r_avail}/${r_total} MB available, pressure full avg60=${r_psi60}% avg300=${r_psi300}%, swap ${r_swap_pct}% of ${r_swt} MB, disk ${r_disk} GB free (report-only; alarm below ${REMOTE_MIN_DISK_FREE_GB} GB)"
    echo "top by RSS on ${rname}:"; echo "$r_top" | sed 's/^/  /'
  fi
  r_low=$(get "$rkey-low-runs" 0); r_psi_runs=$(get "$rkey-psi-runs" 0)
  if [ "$r_avail" -lt "$MIN_AVAIL_MB" ]; then r_low=$((r_low + 1)); else r_low=0; fi
  if [ "${r_psi300:-0}" -ge "$PSI_FULL_AVG300" ]; then r_psi_runs=$((r_psi_runs + 1)); else r_psi_runs=0; fi
  put "$rkey-low-runs" "$r_low"; put "$rkey-psi-runs" "$r_psi_runs"
  r_problems=(); r_kinds=""
  if [ "$r_low" -ge 2 ] || [ "$r_avail" -lt "$CRIT_AVAIL_MB" ]; then
    r_problems+=("${rname}: only ${r_avail} MB available of ${r_total} MB"); r_kinds+="mem "
  fi
  [ "$r_psi_runs" -ge 2 ] && { r_problems+=("${rname}: memory pressure sustained: full avg300=${r_psi300}% for ${r_psi_runs} checks"); r_kinds+="psi "; }
  [ "${r_disk:-999}" -lt "$REMOTE_MIN_DISK_FREE_GB" ] && { r_problems+=("${rname}: disk nearly full: ${r_disk} GB free on /"); r_kinds+="disk "; }
  [ "${r_swt:-0}" -gt 0 ] && [ "$r_swap_pct" -ge "$MAX_SWAP_PCT" ] && { r_problems+=("${rname}: swap ${r_swap_pct}% used"); r_kinds+="swap "; }
  r_crit=0; { [ "$r_avail" -lt "$CRIT_AVAIL_MB" ] || [ "${r_psi60:-0}" -ge 40 ] || [ "${r_disk:-999}" -lt 3 ]; } && { r_crit=1; r_kinds+="crit "; }
  # On a report-only machine a kind of problem already alerted (crit counts as its own kind) repeats at most every
  # REMOTE_REPEAT_MIN minutes, even if it clears and comes back in between; a new kind alerts at once.
  sent_kinds=""; [ $(( now - $(get "$rkey-sent" 0) )) -lt $(( REMOTE_REPEAT_MIN * 60 )) ] && sent_kinds=$(get "$rkey-kinds")
  new_kind=0; for k in $r_kinds; do [[ " $sent_kinds " == *" $k "* ]] || new_kind=1; done
  if [ "$new_kind" = 1 ]; then
    problems+=("${r_problems[@]}"); alert_hosts+=("$rname")
    [ -n "$sent_kinds" ] || put "$rkey-sent" "$now"
    put "$rkey-kinds" "$sent_kinds $r_kinds"
    note_remote+=" ${rname} is report-only (ssh ${rtarget}); host-watch changed nothing there. Top by RSS on ${rname}: $(echo "$r_top" | paste -sd ';' - | sed 's/;/; /g')."
    [ "$r_crit" = 1 ] && urgent=1
  fi
done

if [ ${#problems[@]} -eq 0 ]; then
  [ "$DRY" = 1 ] && [ "$restarted" = 0 ] && echo "all well: nothing to do"
  exit 0
fi

case ${#alert_hosts[@]} in
  1) hosts_label="${alert_hosts[0]}" ;;
  *) hosts_label="$(printf '%s, ' "${alert_hosts[@]:0:${#alert_hosts[@]}-1}")"; hosts_label="${hosts_label%, } and ${alert_hosts[-1]}" ;;
esac
title="$hosts_label resources"
summary=$(printf '%s; ' "${problems[@]}"); summary=${summary%; }
[ "${alert_hosts[0]}" = "$HOST_NAME" ] || note_local=""
note="${title} ($(stamp)): ${summary}. ${note_local}${note_remote} Follow $PINGU_ENGINE/docs/OPERATIONS.md."
note="${note//.  /. }"
last_esc=$(get last-escalation 0)
can_thread=1
[ $(( now - last_esc )) -lt $(( ESCALATE_EVERY_MIN * 60 )) ] && can_thread=0
[ -e "$AWAY_FILE" ] && [ "$urgent" = 0 ] && can_thread=0

if [ "$DRY" = 1 ]; then
  echo "problem: $summary"
  echo "note: $note"
  if [ "$can_thread" = 1 ]; then echo "would start a lead-bot thread \"${title}\" (urgent=$urgent)"
  else echo "would append to $HEARTBEAT_PENDING (thread rate-limited or ${OWNER_NAME} away)"; fi
  exit 0
fi

if [ "$can_thread" = 1 ] && printf '%s\n\nhost-watch (model-free, every 15 min) found a resource problem it is not allowed to fix itself (urgent=%s). Work through %s, recheck after 2 minutes, and append what you did to the daily log under memory/daily/ in the data dir. Never kill pingu-server, tailscaled, sshd or claude processes of running threads. If nothing needs %s, reply exactly NO_REPLY.%s' "$note" "$urgent" "$PINGU_ENGINE/docs/OPERATIONS.md" "$OWNER_NAME" "$(routine_escalate "$LEAD_BOT" schedule "$title")" \
    | "$PINGU_SEND" "$LEAD_BOT" --title "$title" --source schedule "${ROUTINE_FLAGS[@]}" > "$STATE/.thread" 2>>"$STATE/log"; then
  put last-escalation "$now"
  "$PINGU_ENGINE/scripts/record-routine.sh" host-watch "$(cat "$STATE/.thread")" 2>/dev/null || true
  log "escalated to the lead bot (thread $(cat "$STATE/.thread")): $summary"
else
  # Once per problem set per hour, so the heartbeat digest doesn't fill with repeats.
  if [ "$(get last-pending-summary)" != "$summary" ] || [ $(( now - $(get last-pending 0) )) -ge 3600 ]; then
    mkdir -p "$(dirname "$HEARTBEAT_PENDING")"
    printf '## %s\n- %s\n\n' "$(stamp)" "$note" >> "$HEARTBEAT_PENDING"
    put last-pending "$now"; put last-pending-summary "$summary"
    log "noted in heartbeat pending.md: $summary"
  fi
fi
