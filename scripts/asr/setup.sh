#!/usr/bin/env bash
# Idempotent installer for local speech-to-text (sherpa-onnx + Parakeet TDT 0.6B v3 int8).
# Installs into $PINGU_ASR_DIR (default ~/.pingu/asr). Safe to re-run: does nothing if all is present.
set -euo pipefail

ASR_DIR="${PINGU_ASR_DIR:-$HOME/.pingu/asr}"
PYTHON="${PINGU_ASR_PYTHON:-python3}"
SHERPA_VERSION="2.0.1"
NUMPY_VERSION="2.5.4"
MODEL_NAME="sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8"
MODEL_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/${MODEL_NAME}.tar.bz2"
MODEL_SHA256="5793d0fd397c5778d2cf2126994d58e9d56b1be7c04d13c7a15bb1b4eafb16bf"
VAD_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx"
VAD_SHA256="9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6"

log() { echo "[asr-setup] $*" >&2; }
changed=0
tmp=""
cleanup() { [ -n "$tmp" ] && rm -rf "$tmp"; return 0; }
trap cleanup EXIT

mkdir -p "$ASR_DIR/models"

# 1. venv + pinned packages
if [ ! -x "$ASR_DIR/venv/bin/python" ]; then
  log "creating venv with $PYTHON"
  "$PYTHON" -m venv "$ASR_DIR/venv"
  changed=1
fi
if ! "$ASR_DIR/venv/bin/python" -c "import sherpa_onnx, numpy, sys; from importlib.metadata import version as v; sys.exit(0 if v('sherpa-onnx')=='$SHERPA_VERSION' and v('numpy')=='$NUMPY_VERSION' else 1)" 2>/dev/null; then
  log "installing sherpa-onnx==$SHERPA_VERSION numpy==$NUMPY_VERSION"
  "$ASR_DIR/venv/bin/pip" install --quiet --disable-pip-version-check "sherpa-onnx==$SHERPA_VERSION" "numpy==$NUMPY_VERSION"
  changed=1
fi

# 2. model
MODEL_DIR="$ASR_DIR/models/$MODEL_NAME"
if [ ! -f "$MODEL_DIR/encoder.int8.onnx" ] || [ ! -f "$MODEL_DIR/decoder.int8.onnx" ] || [ ! -f "$MODEL_DIR/joiner.int8.onnx" ] || [ ! -f "$MODEL_DIR/tokens.txt" ]; then
  tmp="$(mktemp -d "$ASR_DIR/dl.XXXXXX")"
  log "downloading $MODEL_NAME (~465 MB)"
  curl -fsSL --retry 3 -o "$tmp/model.tar.bz2" "$MODEL_URL"
  echo "$MODEL_SHA256  $tmp/model.tar.bz2" | sha256sum -c --quiet - || { log "model checksum mismatch"; exit 1; }
  rm -rf "$MODEL_DIR"
  tar -xjf "$tmp/model.tar.bz2" -C "$ASR_DIR/models" --exclude='*/test_wavs'
  [ -f "$MODEL_DIR/encoder.int8.onnx" ] || { log "model extraction failed"; exit 1; }
  changed=1
fi

# 3. silero VAD (used to split long audio on silence)
VAD="$ASR_DIR/models/silero_vad.onnx"
if [ ! -f "$VAD" ]; then
  [ -n "$tmp" ] || tmp="$(mktemp -d "$ASR_DIR/dl.XXXXXX")"
  log "downloading silero_vad.onnx"
  curl -fsSL --retry 3 -o "$tmp/silero_vad.onnx" "$VAD_URL"
  echo "$VAD_SHA256  $tmp/silero_vad.onnx" | sha256sum -c --quiet - || { log "vad checksum mismatch"; exit 1; }
  mv "$tmp/silero_vad.onnx" "$VAD"
  changed=1
fi

if ! command -v ffmpeg >/dev/null 2>&1 && [ ! -x "$HOME/.local/bin/ffmpeg" ]; then
  log "WARNING: ffmpeg not found on PATH or in ~/.local/bin"
fi

if [ "$changed" = 1 ]; then log "done"; else log "already installed, nothing to do"; fi
