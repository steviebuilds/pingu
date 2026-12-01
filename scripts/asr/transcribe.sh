#!/usr/bin/env bash
# Usage: transcribe.sh <audio-file>
#        transcribe.sh --warm
# Local speech-to-text (Parakeet TDT 0.6B v3 via sherpa-onnx). Prints ONE line of JSON on stdout:
#   {"text":"...","durationSec":42.1,"elapsedMs":1234,"loadMs":800}
# Non-zero exit + message on stderr on failure.
#
# --warm: start the resident daemon in the background if it is not running or starting, print nothing,
#         exit 0 at once. Call it when a recording starts so the model is loaded by the time it ends.
#
# Env: PINGU_ASR_DIR (default ~/.pingu/asr), PINGU_ASR_THREADS (default 6),
#      PINGU_ASR_AUTOSTART (default 1: start the daemon after a per-job run; 0 disables).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ASR_DIR="${PINGU_ASR_DIR:-$HOME/.pingu/asr}"
export PINGU_ASR_DIR="$ASR_DIR"
export PINGU_ASR_THREADS="${PINGU_ASR_THREADS:-6}"
export PINGU_ASR_AUTOSTART="${PINGU_ASR_AUTOSTART:-1}"

SOCK="$ASR_DIR/asr.sock"
LOCK="$ASR_DIR/daemon.lock"
PY="$ASR_DIR/venv/bin/python"

fail() { echo "asr: $*" >&2; exit 1; }

# True while a daemon (starting or serving) holds its lifetime flock.
daemon_lock_held() { ( exec 9>>"$LOCK"; ! flock -n 9 ) 2>/dev/null; }

# The daemon gets its own session so a process-group kill of a job never takes it down.
start_daemon() {
  nohup setsid "$PY" -I "$SCRIPT_DIR/asr-daemon.py" >>"$ASR_DIR/daemon.log" 2>&1 </dev/null &
}

if [ "${1:-}" = "--warm" ]; then
  [ -x "$PY" ] || fail "not installed: run $SCRIPT_DIR/setup.sh"
  if ! daemon_lock_held; then   # a second daemon would exit quietly on the lock anyway
    start_daemon
    # The daemon takes its lock within ~50 ms of starting; wait for that (max 0.5 s) so a transcribe
    # started straight after sees "daemon loading" and waits for it instead of loading its own model.
    for _ in $(seq 25); do sleep 0.02; daemon_lock_held && break; done
  fi
  exit 0
fi

[ $# -eq 1 ] || { echo "usage: $0 <audio-file> | --warm" >&2; exit 2; }
IN="$1"
[ -f "$IN" ] || fail "file not found: $IN"
[ -s "$IN" ] || fail "file is empty: $IN"

FFMPEG="$(command -v ffmpeg || true)"
[ -n "$FFMPEG" ] || FFMPEG="$HOME/.local/bin/ffmpeg"
[ -x "$FFMPEG" ] || fail "ffmpeg not found"
[ -x "$PY" ] || fail "not installed: run $SCRIPT_DIR/setup.sh"

# Remove temp dirs left by killed jobs (SIGKILL skips cleanup).
find "${TMPDIR:-/tmp}" -maxdepth 1 -type d -name 'pingu-asr.*' -mmin +10 -exec rm -rf {} + 2>/dev/null || true

TMP="$(mktemp -d "${TMPDIR:-/tmp}/pingu-asr.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

if ! "$FFMPEG" -nostdin -v error -i "$IN" -vn -ac 1 -ar 16000 -c:a pcm_s16le -f wav "$TMP/in.wav" 2>"$TMP/ffmpeg.err"; then
  fail "cannot decode audio, not a supported audio file? ($(head -c 300 "$TMP/ffmpeg.err" | tr '\n' ' '))"
fi
[ -s "$TMP/in.wav" ] || fail "no audio stream in $IN"

# Prefer the resident daemon. If one is still loading (e.g. right after --warm), wait up to ~6 s for its
# socket rather than loading a second model; stop waiting early if the daemon goes away.
if ! [ -S "$SOCK" ] && daemon_lock_held; then
  for _ in $(seq 60); do
    sleep 0.1
    [ -S "$SOCK" ] && break
    daemon_lock_held || break
  done
fi
if [ -S "$SOCK" ]; then
  if out="$("$PY" -I "$SCRIPT_DIR/asr-client.py" "$SOCK" "$TMP/in.wav" 2>/dev/null)" && [ -n "$out" ]; then
    echo "$out"
    exit 0
  fi
fi

# Per-job fallback. exec so the worker is this process (a kill of the job reaches it); transcribe.py
# removes the temp dir itself, and after printing the result starts the daemon (own session) if
# PINGU_ASR_AUTOSTART=1, so it never competes with this job's model load.
trap - EXIT
PINGU_ASR_CLEANUP="$TMP" exec "$PY" -I "$SCRIPT_DIR/transcribe.py" "$TMP/in.wav"
