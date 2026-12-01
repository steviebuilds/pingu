#!/usr/bin/env bash
# Marks an open customer alarm as waiting on the owner or a third party, so its
# thread stops repeating every hour: no hourly model run and no push, only one model-free reminder note every
# CB_REMIND_SECS (4 h), and straight away if the check's details change (scripts/lib/customer-broken.sh).
# Marking waiting is itself no change: it refreshes the issue's binding, so the next delivery stays silent. Clearing is
# a change (the hourly chasing resumes).
#
# Usage:
#   customer-waiting.sh <key|what> <gate-id> "<who or what it waits on>"   mark waiting (gate-id: the Q number, e.g. Q12)
#   customer-waiting.sh --clear <key|what>                                 the wait is over
#   customer-waiting.sh --bind <key|what> <thread-id>                     bind an open issue to an existing thread (no run)
#   customer-waiting.sh --list                                             open issues with key, thread and waiting state
# <key|what> is the issue's key (the "[key: ...]" tag in the alarm prompt) or its name as the check prints it
# (case-insensitive); it must match exactly one open issue. Exit 0 done, 1 no (or no single) match, 2 bad usage.
# Set by $PINGU_BOT, else "manual". Overridable (env): CUSTOMER_STATE, PINGU_ENV_FILE.
set -uo pipefail

. "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
pingu_load_env
CB_STATE="${CUSTOMER_STATE:-$PINGU_DATA/state/customer}"
# shellcheck source=lib/customer-broken.sh
. "$PINGU_ENGINE/scripts/lib/customer-broken.sh"

USAGE='usage: customer-waiting.sh <key|what> <gate-id> "<who or what>" | --clear <key|what> | --bind <key|what> <thread-id> | --list'
die() { echo "customer-waiting: $1" >&2; exit "${2:-1}"; }

# resolve <key|what> <include waiting-only keys 0|1>: prints the one matching key, or dies.
resolve() {
  local q="$1" extra="$2" f k since check what d matches=()
  if [ -f "$CB_STATE/open/$q" ] || { [ "$extra" = 1 ] && [ -f "$CB_STATE/waiting/$q" ]; }; then printf '%s' "$q"; return 0; fi
  while IFS=$'\t' read -r since check what d k; do
    [ "${what,,}" = "${q,,}" ] && matches+=("$k")
  done < <(cb_open)
  [ ${#matches[@]} -eq 1 ] && { printf '%s' "${matches[0]}"; return 0; }
  if [ ${#matches[@]} -gt 1 ]; then die "\"$q\" matches ${#matches[@]} open issues; use one of the keys: ${matches[*]}"; fi
  die "no open customer issue matches \"$q\". Open issues: $(cb_open | cut -f5 | tr '\n' ' ')"
}

# group_keys <thread id> [extra key]: the open issues bound to that thread (plus the extra one), one key per line.
group_keys() {
  local since check what d k t
  while IFS=$'\t' read -r since check what d k; do
    t=""; [ -f "$CB_STATE/thread/$k" ] && IFS=$'\t' read -r t _ < "$CB_STATE/thread/$k"
    if [ "$t" = "$1" ] || [ "$k" = "${2:-}" ]; then printf '%s\n' "$k"; fi
  done < <(cb_open)
}

# details_of <key>: the issue's current details.
details_of() { local since check what d k; while IFS=$'\t' read -r since check what d k; do [ "$k" = "$1" ] && printf '%s' "$d"; done < <(cb_open); }

bind_group() {
  local tid="$1" keys="$2" sig="$3" now k t last glast=0
  now=$(date +%s)
  while IFS= read -r k; do
    [ -n "$k" ] && [ -f "$CB_STATE/thread/$k" ] || continue
    t=""; last=""; IFS=$'\t' read -r t last _ < "$CB_STATE/thread/$k"
    [ "$t" = "$tid" ] && [[ "$last" =~ ^[0-9]+$ ]] && [ "$last" -gt "$glast" ] && glast="$last"
  done <<< "$keys"
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    printf '%s\t%s\t%s\t%s\n' "$tid" "$glast" "$sig" "$now" > "$CB_STATE/thread/$k.tmp" && mv "$CB_STATE/thread/$k.tmp" "$CB_STATE/thread/$k"
  done <<< "$keys"
}

# snap_of <key>: records the issue's current details and waiting gate as the last delivered state.
snap_of() {
  local k="$1" gate=""
  [ -f "$CB_STATE/waiting/$k" ] && IFS=$'\t' read -r gate _ < "$CB_STATE/waiting/$k"
  printf '%s\t%s\n' "$(details_of "$k")" "$gate" > "$CB_STATE/snap/$k"
}

case "${1:-}" in
  --list)
    [ $# -eq 1 ] || die "$USAGE" 2
    n=0
    while IFS=$'\t' read -r since check what d k; do
      n=$((n + 1))
      tid="none"; [ -f "$CB_STATE/thread/$k" ] && IFS=$'\t' read -r tid _ < "$CB_STATE/thread/$k"
      if [ -f "$CB_STATE/waiting/$k" ]; then
        IFS=$'\t' read -r gate wsince who by < "$CB_STATE/waiting/$k"
        state="waiting on $gate ($who) since $(cb_when "${wsince:-0}"), set by ${by:-manual}"
      else state="not waiting"; fi
      printf '%s  thread %s  %s\n' "$k" "$tid" "$state"
    done < <(cb_open)
    [ "$n" -gt 0 ] || echo "No open customer issues."
    ;;
  --clear)
    [ $# -eq 2 ] || die "$USAGE" 2
    cb_lock
    k=$(resolve "$2" 1) || { cb_unlock; exit 1; }
    if [ -f "$CB_STATE/waiting/$k" ]; then rm -f "$CB_STATE/waiting/$k"; echo "$k: no longer waiting."
    else echo "$k: wasn't waiting."; fi
    cb_unlock
    ;;
  --bind)
    [ $# -eq 3 ] || die "$USAGE" 2
    [[ "$3" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]] || die "thread id \"$3\" doesn't look like a Pingu thread id" 2
    cb_lock
    k=$(resolve "$2" 0) || { cb_unlock; exit 1; }
    keys=$(group_keys "$3" "$k")
    sig=$(CB_ONLY="$keys"$'\n' cb_sig)
    bind_group "$3" "$keys" "$sig"
    snap_of "$k"
    cb_unlock
    echo "$k: bound to thread $3. The next check continues it there; nothing is sent now."
    ;;
  ""|-h|--help|--*) die "$USAGE" 2 ;;
  *)
    [ $# -eq 3 ] || die "$USAGE" 2
    gate="$2"; who=$(printf '%s' "$3" | cb_clean 200)
    [[ "$gate" =~ ^[A-Za-z0-9?_-]+$ ]] || die "gate id \"$gate\" should be the Q number, e.g. Q12" 2
    [ -n "${who// /}" ] || die "say who or what it waits on" 2
    cb_lock
    k=$(resolve "$1" 0) || { cb_unlock; exit 1; }
    tid=""; [ -f "$CB_STATE/thread/$k" ] && IFS=$'\t' read -r tid _ < "$CB_STATE/thread/$k"
    keys=""; before=""; olds="x"
    if [ -n "$tid" ]; then   # the group's signature before and after: when nothing else differs, marking waiting is no change
      keys=$(group_keys "$tid")
      before=$(CB_ONLY="$keys"$'\n' cb_sig)
      olds=$(while IFS= read -r g; do [ -n "$g" ] && { IFS=$'\t' read -r _ _ s _ < "$CB_STATE/thread/$g"; printf '%s\n' "$s"; }; done <<< "$keys" | sort -u)
    fi
    printf '%s\t%s\t%s\t%s\n' "$gate" "$(date +%s)" "$who" "$(printf '%s' "${PINGU_BOT:-manual}" | cb_clean 40)" > "$CB_STATE/waiting/$k.tmp" && mv "$CB_STATE/waiting/$k.tmp" "$CB_STATE/waiting/$k"
    if [ -n "$tid" ] && [ "$olds" = "$before" ]; then
      after=$(CB_ONLY="$keys"$'\n' cb_sig)
      while IFS= read -r g; do
        [ -n "$g" ] || continue
        IFS=$'\t' read -r t l _ c < "$CB_STATE/thread/$g"
        printf '%s\t%s\t%s\t%s\n' "$t" "$l" "$after" "$c" > "$CB_STATE/thread/$g.tmp" && mv "$CB_STATE/thread/$g.tmp" "$CB_STATE/thread/$g"
      done <<< "$keys"
      snap_of "$k"
    fi
    cb_unlock
    echo "$k: waiting on $gate ($who). The thread stays quiet; the owner is reminded every $(cb_dur "$CB_REMIND_SECS") and on any change."
    ;;
esac
