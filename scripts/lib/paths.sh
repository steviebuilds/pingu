#!/usr/bin/env bash
# Shared path resolution for every engine script and bin/ tool.
# Source it, never run it:  . "$(dirname "$(readlink -f "$0")")/lib/paths.sh"
# Sets PINGU_ENGINE (the checkout this file lives in), PINGU_DATA (the owner's
# data dir, realpath'd) and exports PINGU_DATA_DIR. Provides pingu_load_env.
# DATA is, in order: $PINGU_DATA_DIR, $PINGU_CREW_DIR, the folder above the invoking script's own (unresolved) location when it holds
# pingu.env or crew.env (so a symlink DATA/bin/x -> ENGINE/bin/x finds DATA with no environment), else ~/.pingu.

_pingu_paths_self="$(readlink -f "${BASH_SOURCE[0]}")"
PINGU_ENGINE="$(cd "$(dirname "$_pingu_paths_self")/../.." && pwd -P)"
unset _pingu_paths_self

_pingu_data_raw="${PINGU_DATA_DIR:-${PINGU_CREW_DIR:-}}"
if [ -z "$_pingu_data_raw" ]; then
  for _pingu_up in .. ../..; do
    _pingu_cand="$(cd "$(dirname "$0")/$_pingu_up" 2>/dev/null && pwd)" || continue
    if [ -f "$_pingu_cand/pingu.env" ] || [ -f "$_pingu_cand/crew.env" ]; then _pingu_data_raw="$_pingu_cand"; break; fi
  done
  unset _pingu_up _pingu_cand
fi
_pingu_data_raw="${_pingu_data_raw:-$HOME/.pingu}"
PINGU_DATA="$(realpath -m "$_pingu_data_raw" 2>/dev/null || readlink -f "$_pingu_data_raw" 2>/dev/null || echo "$_pingu_data_raw")"
unset _pingu_data_raw
export PINGU_ENGINE PINGU_DATA
export PINGU_DATA_DIR="$PINGU_DATA"

pingu_env_file() {
  if [ -n "${PINGU_ENV_FILE:-}" ]; then printf '%s\n' "$PINGU_ENV_FILE"; return; fi
  if [ -f "$PINGU_DATA/pingu.env" ]; then printf '%s\n' "$PINGU_DATA/pingu.env"
  elif [ -f "$PINGU_DATA/crew.env" ]; then printf '%s\n' "$PINGU_DATA/crew.env"
  else printf '%s\n' "$PINGU_DATA/pingu.env"; fi
}

pingu_load_env() {
  local f saved k line
  f="$(pingu_env_file)"
  [ -f "$f" ] || return 0
  saved=""
  while IFS= read -r line; do
    k="${line%%=*}"
    k="${k#export }"
    case "$k" in ''|*[!A-Za-z0-9_]*) continue ;; esac
    if [ -n "${!k+x}" ]; then saved="$saved $k"; fi
  done < <(grep -E '^(export )?[A-Za-z_][A-Za-z0-9_]*=' "$f" 2>/dev/null || true)
  local -a restore=()
  for k in $saved; do restore+=("$k=${!k}"); done
  set -a
  . "$f"
  set +a
  local kv
  for kv in "${restore[@]}"; do
    export "${kv%%=*}=${kv#*=}"
  done
  PINGU_DATA_DIR="$PINGU_DATA"
  export PINGU_DATA_DIR
}
