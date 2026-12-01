#!/usr/bin/env bash
# Usage: level.sh <in.m4a|mp4> <out.m4a|mp4>
# Brings a quiet voice note up to speaking level. Measures integrated loudness (ffmpeg ebur128); below
# -30 LUFS it applies plain gain towards -23 LUFS (at most +30 dB) with an 80 Hz high-pass and a limiter at
# about -1 dBFS, and writes the result to <out> as mono AAC 48 kbit/s at the input's sample rate (mp4,
# +faststart): a temp file in <out>'s folder, then an atomic rename. <in> is never changed.
# Prints ONE line of JSON on stdout: {"lufs":-45.6,"gainDb":22.6}. gainDb 0 and nothing written when the note
# is loud enough or the loudness can't be measured (silence). An <out> that already exists is reused as is.
# Non-zero exit + message on stderr on real errors.
#
# Env: PINGU_LEVEL_THRESHOLD_LUFS (-30), PINGU_LEVEL_TARGET_LUFS (-23), PINGU_LEVEL_MAX_GAIN_DB (30).
set -euo pipefail

fail() { echo "level: $*" >&2; exit 1; }

[ $# -eq 2 ] || { echo "usage: $0 <in.m4a|mp4> <out.m4a|mp4>" >&2; exit 2; }
IN="$1"
OUT="$2"
[ -f "$IN" ] || fail "file not found: $IN"
[ -s "$IN" ] || fail "file is empty: $IN"
[ "$IN" != "$OUT" ] || fail "input and output are the same file"
case "${OUT##*.}" in
  m4a|mp4) ;;
  *) fail "output must be .m4a or .mp4: $OUT" ;;
esac

FFMPEG="$(command -v ffmpeg || true)"
[ -n "$FFMPEG" ] || FFMPEG="$HOME/.local/bin/ffmpeg"
[ -x "$FFMPEG" ] || fail "ffmpeg not found"

THRESHOLD="${PINGU_LEVEL_THRESHOLD_LUFS:--30}"
TARGET="${PINGU_LEVEL_TARGET_LUFS:--23}"
MAX_GAIN="${PINGU_LEVEL_MAX_GAIN_DB:-30}"
SILENCE_FLOOR=-65

OUT_DIR="$(dirname "$OUT")"
TMP_OUT=""
trap '[ -z "$TMP_OUT" ] || rm -f "$TMP_OUT"' EXIT

if ! MEASURE="$("$FFMPEG" -nostdin -hide_banner -i "$IN" -vn -af ebur128=framelog=quiet -f null - 2>&1)"; then
  fail "cannot decode audio ($(printf '%s' "$MEASURE" | tail -c 300 | tr '\n' ' '))"
fi
LUFS="$(printf '%s\n' "$MEASURE" | grep -A1 'Integrated loudness' | grep -o 'I: *[-0-9.]*' | head -1 | awk '{print $2}' || true)"

unchanged() { printf '{"lufs":%s,"gainDb":0}\n' "${1:-null}"; exit 0; }

case "$LUFS" in
  ''|*[!0-9.-]*|-|-.) unchanged ;;
esac
if ! awk -v i="$LUFS" -v floor="$SILENCE_FLOOR" 'BEGIN{exit !(i+0 > floor+0)}'; then unchanged; fi
LUFS="$(awk -v i="$LUFS" 'BEGIN{printf "%.1f", i}')"
if ! awk -v i="$LUFS" -v t="$THRESHOLD" 'BEGIN{exit !(i+0 < t+0)}'; then unchanged "$LUFS"; fi

GAIN="$(awk -v i="$LUFS" -v t="$TARGET" -v m="$MAX_GAIN" 'BEGIN{g=t-i; if(g>m)g=m; if(g<0)g=0; printf "%.1f", g}')"

if [ -s "$OUT" ]; then
  printf '{"lufs":%s,"gainDb":%s}\n' "$LUFS" "$GAIN"
  exit 0
fi

find "$OUT_DIR" -maxdepth 1 -type f -name '.level.*' -mmin +10 -delete 2>/dev/null || true
TMP_OUT="$(mktemp "$OUT_DIR/.level.XXXXXX")"
if ! ENCODE="$("$FFMPEG" -nostdin -v error -y -i "$IN" -vn -map_metadata 0 \
    -af "highpass=f=80,volume=${GAIN}dB,alimiter=limit=0.89:level=false" \
    -ac 1 -c:a aac -b:a 48k -movflags +faststart -f mp4 "$TMP_OUT" 2>&1)"; then
  fail "cannot encode levelled audio ($(printf '%s' "$ENCODE" | tail -c 300 | tr '\n' ' '))"
fi
[ -s "$TMP_OUT" ] || fail "levelled file is empty"

chmod --reference="$IN" "$TMP_OUT" 2>/dev/null || true
mv -f "$TMP_OUT" "$OUT"
TMP_OUT=""
printf '{"lufs":%s,"gainDb":%s}\n' "$LUFS" "$GAIN"
