#!/usr/bin/env python3
"""Transcribe a 16 kHz mono 16-bit WAV with sherpa-onnx + Parakeet TDT 0.6B v3 int8.

Normally called by transcribe.sh (which does the ffmpeg conversion). Prints one JSON line:
  {"text": "...", "durationSec": 42.1, "elapsedMs": 1234, "loadMs": 800}

Audio longer than CHUNK_THRESHOLD_SEC is split at silences (silero VAD) into chunks of at most
CHUNK_MAX_SEC, transcribed one by one and joined with spaces.
"""
import json
import os
import shutil
import signal
import subprocess
import sys
import time
import wave

import numpy as np
import sherpa_onnx

ASR_DIR = os.environ.get("PINGU_ASR_DIR", os.path.expanduser("~/.pingu/asr"))
MODEL_DIR = os.path.join(ASR_DIR, "models", "sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8")
VAD_MODEL = os.path.join(ASR_DIR, "models", "silero_vad.onnx")
SAMPLE_RATE = 16000
CHUNK_THRESHOLD_SEC = float(os.environ.get("PINGU_ASR_CHUNK_THRESHOLD", "90"))
CHUNK_MAX_SEC = float(os.environ.get("PINGU_ASR_CHUNK_MAX", "60"))


def default_threads():
    try:
        return int(os.environ.get("PINGU_ASR_THREADS", "6"))
    except ValueError:
        return 6


def make_recognizer(num_threads):
    return sherpa_onnx.OfflineRecognizer.from_transducer(
        encoder=os.path.join(MODEL_DIR, "encoder.int8.onnx"),
        decoder=os.path.join(MODEL_DIR, "decoder.int8.onnx"),
        joiner=os.path.join(MODEL_DIR, "joiner.int8.onnx"),
        tokens=os.path.join(MODEL_DIR, "tokens.txt"),
        num_threads=num_threads,
        sample_rate=SAMPLE_RATE,
        feature_dim=128,
        decoding_method="greedy_search",
        model_type="nemo_transducer",
    )


def read_wav(path):
    with wave.open(path, "rb") as w:
        if w.getframerate() != SAMPLE_RATE or w.getnchannels() != 1 or w.getsampwidth() != 2:
            raise ValueError("expected 16 kHz mono 16-bit WAV")
        raw = w.readframes(w.getnframes())
    return np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0


def decode(rec, samples):
    s = rec.create_stream()
    s.accept_waveform(SAMPLE_RATE, samples)
    rec.decode_stream(s)
    return s.result.text.strip()


def vad_chunks(samples):
    """Return (start, end) sample ranges: split at silences, each at most CHUNK_MAX_SEC long."""
    cfg = sherpa_onnx.VadModelConfig()
    cfg.silero_vad.model = VAD_MODEL
    cfg.silero_vad.min_silence_duration = 0.4
    cfg.silero_vad.max_speech_duration = CHUNK_MAX_SEC / 2  # force-split very long speech runs
    cfg.sample_rate = SAMPLE_RATE
    vad = sherpa_onnx.VoiceActivityDetector(cfg, buffer_size_in_seconds=60)
    win = cfg.silero_vad.window_size
    segs = []

    def drain():
        while not vad.empty():
            seg = vad.front
            segs.append((seg.start, seg.start + len(seg.samples)))
            vad.pop()

    for i in range(0, len(samples), win):
        vad.accept_waveform(samples[i:i + win])
        drain()
    vad.flush()
    drain()
    if not segs:
        return []
    # Group neighbouring speech segments into chunks of at most CHUNK_MAX_SEC, cutting in the gaps.
    maxn = int(CHUNK_MAX_SEC * SAMPLE_RATE)
    chunks = []
    cs, ce = segs[0]
    for s, e in segs[1:]:
        if e - cs <= maxn:
            ce = e
        else:
            chunks.append((cs, ce))
            cs, ce = s, e
    chunks.append((cs, ce))
    pad = int(0.2 * SAMPLE_RATE)
    return [(max(0, s - pad), min(len(samples), e + pad)) for s, e in chunks]


def transcribe_samples(rec, samples):
    dur = len(samples) / SAMPLE_RATE
    if dur <= CHUNK_THRESHOLD_SEC:
        return decode(rec, samples)
    parts = []
    for s, e in vad_chunks(samples):
        t = decode(rec, samples[s:e])
        if t:
            parts.append(t)
    return " ".join(parts)


def cleanup():
    d = os.environ.get("PINGU_ASR_CLEANUP")
    if d:
        shutil.rmtree(d, ignore_errors=True)


def start_daemon():
    """Start the resident daemon in its own session (a group kill of this job must not reach it).
    Its flock makes a second start exit quietly."""
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "asr-daemon.py")
    log = open(os.path.join(ASR_DIR, "daemon.log"), "ab")
    subprocess.Popen(
        [sys.executable, "-I", script],
        stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True, close_fds=True,
    )


def main():
    if len(sys.argv) != 2:
        print("usage: transcribe.py <16k-mono.wav>", file=sys.stderr)
        return 2
    for p in (MODEL_DIR, VAD_MODEL):
        if not os.path.exists(p):
            print(f"asr: missing {p} (run scripts/asr/setup.sh)", file=sys.stderr)
            return 3
    samples = read_wav(sys.argv[1])
    cleanup()  # audio is in memory; drop the temp dir now so a later kill leaves nothing behind
    t0 = time.perf_counter()
    rec = make_recognizer(default_threads())
    t1 = time.perf_counter()
    text = transcribe_samples(rec, samples)
    t2 = time.perf_counter()
    print(json.dumps({
        "text": text,
        "durationSec": round(len(samples) / SAMPLE_RATE, 1),
        "elapsedMs": round((t2 - t0) * 1000),
        "loadMs": round((t1 - t0) * 1000),
    }, ensure_ascii=False), flush=True)
    if os.environ.get("PINGU_ASR_AUTOSTART", "1") == "1":
        try:
            start_daemon()
        except OSError:
            pass
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # noqa: BLE001
        print(f"asr: {type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(1)
    finally:
        cleanup()
