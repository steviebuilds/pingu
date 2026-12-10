#!/usr/bin/env bash
# Model-free disk cleanup for the Pingu host, run by host-watch.sh once a day and hourly while disk is low.
# Removes only what can be recreated or is already saved elsewhere:
#   - git worktrees under PINGU_DEV_ROOT idle IDLE_DAYS+ days, with no process inside them; plain
#     `git worktree remove` (no --force) refuses any with modified or untracked files; any with
#     ignored files other than build caches (.env.local, firmware builds) are kept; a HEAD not on
#     a remote branch is first kept as refs/archive/wt-<name>-<sha7> in the main clone
#   - folders matching PINGU_CLEANUP_CACHE_GLOBS (space-separated globs, e.g. "$HOME/.cache/agent-*")
#     with nothing newer than CACHE_DAYS days
#   - .turbo/cache entries older than CACHE_DAYS days in each clone under PINGU_DEV_ROOT
#   - yarn, npm, pnpm and pip caches when free disk is below PKG_CACHE_BELOW_GB
#   - /tmp is RAM on hosts where it is a tmpfs, so old scratch there is removed: /tmp/.pnpm-store,
#     /tmp/critic-* and every other top-level file or folder owned by the running user (kits, caches,
#     downloads) with nothing newer than TMP_DAYS days (the first two: TMP_FAST_HOURS hours). critic-* and
#     claude-<uid> are written to all day, so they are never idle as a whole: their stale children (critic-*)
#     and stale tool output (claude-<uid>: */tasks/*.output and */tool-results/*, nothing else) go after TMP_FAST_HOURS hours instead. Never
#     touched: other users' files, sockets, symlinks, systemd/tmux/ssh/snap entries, anything holding a git
#     checkout (.git within three levels), anything a process has as its working directory or
#     mentions on its command line, anything with an open file. The whole /tmp step is skipped while a
#     heavy job (the default bin/heavy lock; lanes such as bulk don't count) is running. Scratch for kits and caches belongs under ~/scratch.
# With PINGU_DEV_ROOT and PINGU_CLEANUP_CACHE_GLOBS unset only the package caches are touched.
# Logs each action to state/host-cleanup/log and prints a one-line summary when it freed anything.
# Usage: host-cleanup.sh [--dry-run]
# Overridable (env): PINGU_DEV_ROOT (or DEV_ROOT) PINGU_CLEANUP_CACHE_GLOBS IDLE_DAYS CACHE_DAYS PKG_CACHE_BELOW_GB HOST_CLEANUP_STATE
#   TMP_DIR TMP_DAYS TMP_FAST_HOURS
set -uo pipefail

. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
pingu_load_env
STATE="${HOST_CLEANUP_STATE:-$PINGU_DATA/state/host-cleanup}"
DEV_ROOT="${PINGU_DEV_ROOT:-${DEV_ROOT:-}}"
CACHE_GLOBS="${PINGU_CLEANUP_CACHE_GLOBS:-}"
IDLE_DAYS="${IDLE_DAYS:-2}"
CACHE_DAYS="${CACHE_DAYS:-3}"
PKG_CACHE_BELOW_GB="${PKG_CACHE_BELOW_GB:-25}"
TMP_DIR="${TMP_DIR:-/tmp}"
TMP_DAYS="${TMP_DAYS:-2}"
TMP_FAST_HOURS="${TMP_FAST_HOURS:-12}"
REGEN_IGNORED='(^|/)(node_modules|__pycache__|\.turbo|\.next|\.expo|dist|coverage|\.cache|\.pytest_cache)(/|$)|\.tsbuildinfo$|\.pyc$'

DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1
mkdir -p "$STATE"
exec 9>"$STATE/.lock"
flock -n 9 || exit 0

stamp() { date -u '+%Y-%m-%dT%H:%MZ'; }
log() {
  if [ "$DRY" = 1 ]; then echo "would: $*"; return; fi
  echo "$(stamp) $*" >> "$STATE/log"
  if [ "$(wc -l < "$STATE/log")" -gt 2000 ]; then
    tail -n 1000 "$STATE/log" > "$STATE/log.tmp" && mv "$STATE/log.tmp" "$STATE/log"
  fi
}
free_gb() { df -BG --output=avail / | awk 'NR==2 { gsub("G", ""); print $1 }'; }

before=$(free_gb)
now=$(date +%s)
idle_secs=$(( IDLE_DAYS * 86400 ))
removed=0; archived=0

busy_dirs=$(for p in /proc/[0-9]*; do readlink "$p/cwd" 2>/dev/null; done | sort -u)

newest_mtime() {
  local w=$1 gitdir
  gitdir=$(git -C "$w" rev-parse --absolute-git-dir 2>/dev/null)
  { find "$w" -maxdepth 2 -not -path '*/node_modules*' -printf '%T@\n' 2>/dev/null
    find "$gitdir" -maxdepth 1 \( -name index -o -name HEAD -o -name logs \) -printf '%T@\n' 2>/dev/null
  } | sort -n | tail -1 | cut -d. -f1
}

for main in ${DEV_ROOT:+"$DEV_ROOT"/*/}; do
  main=${main%/}
  [ -L "$main" ] && continue
  [ -d "$main/.git" ] || continue
  git -C "$main" worktree prune 2>/dev/null
  while read -r w; do
    [ "$w" = "$main" ] && continue
    [ -d "$w" ] || continue
    if printf '%s\n' "$busy_dirs" | grep -qF -- "$w"; then continue; fi
    m=$(newest_mtime "$w"); [ -n "$m" ] || continue
    [ $(( now - m )) -lt "$idle_secs" ] && continue
    [ -n "$(git -C "$w" status --porcelain 2>/dev/null | head -1)" ] && continue
    keep=$(git -C "$w" status --porcelain --ignored 2>/dev/null | sed -n 's/^!! //p' \
      | grep -vE "$REGEN_IGNORED" | head -1)
    if [ -n "$keep" ]; then log "kept worktree $w: ignored file $keep isn't a cache"; continue; fi
    head=$(git -C "$w" rev-parse HEAD 2>/dev/null) || continue
    if [ -z "$(git -C "$w" branch -r --contains "$head" 2>/dev/null | head -1)" ]; then
      ref="refs/archive/wt-$(basename "$w")-${head:0:7}"
      if [ "$DRY" = 0 ] && ! git -C "$main" show-ref -q --verify "$ref"; then
        git -C "$main" update-ref "$ref" "$head" "" || continue
      fi
      archived=$((archived + 1))
      log "archived $w HEAD $head as $ref in $main"
    fi
    if [ "$DRY" = 1 ]; then log "remove worktree $w"; removed=$((removed + 1)); continue; fi
    if git -C "$main" worktree remove "$w" 2>>"$STATE/log"; then
      removed=$((removed + 1)); log "removed worktree $w"
    fi
  done < <(git -C "$main" worktree list --porcelain 2>/dev/null | awk '/^worktree /{ sub(/^worktree /, ""); print }')
done

caches=0
for d in $CACHE_GLOBS; do
  d=${d%/}
  [ -d "$d" ] || continue
  recent=$(find "$d" -newermt "-${CACHE_DAYS} days" -print -quit 2>/dev/null) || continue
  [ -n "$recent" ] && continue
  log "remove stale cache $d ($(du -sh "$d" 2>/dev/null | cut -f1))"
  [ "$DRY" = 0 ] && rm -rf -- "$d"
  caches=$((caches + 1))
done

for t in ${DEV_ROOT:+"$DEV_ROOT"/*/.turbo/cache}; do
  [ -d "$t" ] || continue
  n=$(find "$t" -type f -mtime +"$CACHE_DAYS" | wc -l)
  [ "$n" -gt 0 ] || continue
  log "prune $n files older than ${CACHE_DAYS}d from $t"
  [ "$DRY" = 0 ] && find "$t" -type f -mtime +"$CACHE_DAYS" -delete
done

heavy_running() {
  local l="${XDG_RUNTIME_DIR:-/tmp}/pingu-heavy.lock"
  [ -e "$l" ] || return 1
  ( exec 8>"$l"; flock -n 8 ) || return 0
  return 1
}

tmp_busy() {
  local e=$1 p
  for p in /proc/[0-9]*; do
    case "$(readlink "$p/cwd" 2>/dev/null)" in "$e"|"$e"/*) return 0;; esac
    [ "$p" = "/proc/$$" ] && continue
    { tr '\0' ' ' < "$p/cmdline" | grep -qF -- "$e"; } 2>/dev/null && return 0
  done
  [ -n "$(lsof -t +D "$e" 2>/dev/null | head -1)" ] && return 0
  return 1
}

tmp_removed=0; tmp_skipped_heavy=0
if [ -d "$TMP_DIR" ] && [ -n "$TMP_DIR" ] && [ "$TMP_DIR" != / ]; then
  if heavy_running; then
    tmp_skipped_heavy=1; log "skipped $TMP_DIR clean-up: a heavy job is running"
  else
    me=$(id -u)
    while IFS= read -r e; do
      name=${e##*/}
      case "$name" in
        systemd-*|tmux-*|ssh-*|snap-*|.ICE-unix|.X11-unix|.XIM-unix|.font-unix|.X*-lock|.pingu*|pingu-heavy*) continue;;
      esac
      [ -L "$e" ] && continue
      [ -f "$e" ] || [ -d "$e" ] || continue
      case "$name" in
        .pnpm-store|critic-*|"claude-$me") limit_min=$(( TMP_FAST_HOURS * 60 ));;
        *) limit_min=$(( TMP_DAYS * 1440 ));;
      esac
      if [ "$name" = "claude-$me" ] && [ -d "$e" ]; then
        out=(find "$e" -type f -user "$me" \( -path '*/tasks/*.output' -o -path '*/tool-results/*' \) -mmin +"$limit_min")
        n=$("${out[@]}" 2>/dev/null | wc -l)
        if [ "$n" -gt 0 ]; then
          log "remove $n stale tool-output files in $e (idle over $(( limit_min / 60 )) h)"
          [ "$DRY" = 0 ] && "${out[@]}" -delete 2>/dev/null
          tmp_removed=$((tmp_removed + n))
        fi
        continue
      fi
      if [[ "$name" == critic-* ]] && [ -d "$e" ] && [ -n "$(find "$e" -mmin -"$limit_min" -print -quit 2>/dev/null)" ]; then
        while IFS= read -r c; do
          [ -L "$c" ] && continue
          [ -n "$(find "$c" -mmin -"$limit_min" -print -quit 2>/dev/null)" ] && continue
          [ -n "$(find "$c" ! -user "$me" -print -quit 2>/dev/null)" ] && continue
          tmp_busy "$c" && continue
          log "remove stale $c ($(du -sh "$c" 2>/dev/null | cut -f1), idle over $(( limit_min / 60 )) h)"
          [ "$DRY" = 0 ] && rm -rf -- "$c"
          tmp_removed=$((tmp_removed + 1))
        done < <(find "$e" -mindepth 1 -maxdepth 1 -user "$me" 2>/dev/null)
        continue
      fi
      [ -n "$(find "$e" -mmin -"$limit_min" -print -quit 2>/dev/null)" ] && continue
      [ -n "$(find "$e" -maxdepth 3 -name .git -print -quit 2>/dev/null)" ] && continue
      [ -n "$(find "$e" ! -user "$me" -print -quit 2>/dev/null)" ] && continue
      tmp_busy "$e" && continue
      log "remove stale $TMP_DIR entry $e ($(du -sh "$e" 2>/dev/null | cut -f1), idle over $(( limit_min / 60 )) h)"
      [ "$DRY" = 0 ] && rm -rf -- "$e"
      tmp_removed=$((tmp_removed + 1))
    done < <(find "$TMP_DIR" -mindepth 1 -maxdepth 1 -user "$me" 2>/dev/null)
  fi
fi

if [ "$(free_gb)" -lt "$PKG_CACHE_BELOW_GB" ]; then
  log "free disk below ${PKG_CACHE_BELOW_GB} GB: cleaning yarn, npm, pnpm and pip caches"
  if [ "$DRY" = 0 ]; then
    command -v yarn >/dev/null && yarn cache clean >/dev/null 2>&1
    command -v npm >/dev/null && npm cache clean --force >/dev/null 2>&1
    rm -rf "$HOME/.npm/_npx"
    command -v pnpm >/dev/null && pnpm store prune >/dev/null 2>&1
    command -v pip >/dev/null && pip cache purge >/dev/null 2>&1
  fi
fi

after=$(free_gb)
if [ "$DRY" = 1 ]; then
  echo "dry run: would remove $removed worktrees ($archived archived first), $caches stale caches, $tmp_removed stale $TMP_DIR entries$([ "$tmp_skipped_heavy" = 1 ] && echo " ($TMP_DIR skipped: heavy job running)"); ${before} GB free now"
elif [ "$after" -gt "$before" ] || [ "$removed" -gt 0 ] || [ "$tmp_removed" -gt 0 ]; then
  summary="host-cleanup: ${before} -> ${after} GB free; removed $removed worktrees ($archived kept as refs/archive), $caches stale caches, $tmp_removed $TMP_DIR entries"
  log "$summary"
  echo "$(stamp) $summary"
fi
