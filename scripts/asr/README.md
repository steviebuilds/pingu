# Local speech-to-text

Free, offline transcription of voice notes with NVIDIA Parakeet TDT 0.6B v3 (int8 ONNX) through
sherpa-onnx. CPU only, no audio leaves the machine. Punctuation and capitalisation come from the model
(25 European languages, English included).

## Install

```
scripts/asr/setup.sh
```

Idempotent. Creates `~/.pingu/asr/venv` (python3 + pinned `sherpa-onnx==2.0.1`, `numpy==2.5.4`), downloads the
model (sha256-checked) to `~/.pingu/asr/models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/` and
`silero_vad.onnx`. About 770 MB on disk. Needs `ffmpeg` on PATH or at `~/.local/bin/ffmpeg`.

## Contract

```
scripts/asr/transcribe.sh <audio-file>
scripts/asr/transcribe.sh --warm      # optional pre-warm, see below
```

Any ffmpeg-readable input (m4a/AAC, wav, ogg, mp3, ...) is converted to 16 kHz mono. Stdout is one JSON line:

```
{"text":"...","durationSec":42.1,"elapsedMs":1234,"loadMs":800}
```

`elapsedMs` includes `loadMs` (0 when the daemon served the job). Failure: non-zero exit, message on stderr
(`asr: ...`), nothing on stdout. Silence gives `"text":""`.

Audio over 90 s is split at silences (silero VAD) into chunks of at most 60 s and the pieces are joined with spaces.
Tested up to 8 minutes (2 GB peak RSS).

Env: `PINGU_ASR_DIR` (default `~/.pingu/asr`), `PINGU_ASR_THREADS` (default 6),
`PINGU_ASR_AUTOSTART` (default 1, see below), `PINGU_ASR_CHUNK_THRESHOLD` / `PINGU_ASR_CHUNK_MAX` (seconds).

## Numbers (a small server, other jobs running)

| Input | Audio | Mode | Wall | Load | Decode | Peak RSS |
|---|---|---|---|---|---|---|
| 10 s TTS note | 6.5 s | per job | 5.7 s | 4.9 s | 0.5 s | 1.1 GB |
| 1 min TTS note | 48 s | per job, 6 threads | 8.6-9.1 s | 4.3-5.0 s | 3.7-3.9 s | 1.5 GB |
| 1 min TTS note | 48 s | daemon | 4.0 s | 0 | 3.9 s | daemon 1.5 GB |
| 1 min LibriVox | 60 s | daemon | 4.7 s | 0 | 4.6 s | |
| 2 min TTS note | 113 s | per job, 8 threads | 15 s | 4.6 s | 10 s | 1.9 GB |
| 8 min TTS | 485 s | per job, 8 threads | 44 s | 4.6 s | 38 s | 2.0 GB |

Threads on the 48 s note (decode ms): 2 = 6150, 4 = 4030, 6 = 3880, 8 = 3260. Going past 4 helps little and
competes with other jobs, hence the default of 6.

Accuracy: TTS notes 0-5 % word error (misses are proper nouns and brand names; "4%" for "four percent"; "traveling"
spelling). Real human speech (LibriVox, Art of War) was essentially perfect apart from "Sun Tzu" -> "Sunzu".

## Per job or resident?

Loading the 650 MB encoder costs ~4.5 s every time, which is more than half of a 1-minute job, so per job
misses the 5 s target (about 9 s). With the resident daemon a 1-minute note takes 4-5 s.

```
~/.pingu/asr/venv/bin/python -I scripts/asr/asr-daemon.py
```

- **Pre-warm:** `scripts/asr/transcribe.sh --warm` starts the daemon in the background if it is not running or
  starting, prints nothing and returns at once (about 20 ms). Call it when a recording starts; the model is
  loaded about 5 s later. Cold `--warm`, then a 48 s note 6 s later: 3.8 s wall.
- **Single instance:** the daemon holds an exclusive flock on `~/.pingu/asr/daemon.lock` for its whole life; any
  second start (concurrent `--warm`, autostart) exits quietly. A stale socket is removed on start.
- **Auto-start (default on, `PINGU_ASR_AUTOSTART=0` disables):** after a per-job run, `transcribe.py` starts the
  daemon, so only the first note after idle pays the ~9 s.
- **Own session:** the daemon is always started with setsid, so killing a job's process group never kills it. The
  per-job worker is `exec`ed from the shell (same PID) and removes its temp dir as soon as the audio is read, so
  a group kill leaves no worker and no temp files. A job killed mid-decode inside the daemon still finishes there
  before the daemon takes the next one (at most ~10 s for 2 minutes of audio).
- **Wedged daemon:** the client waits at most 10 s + 0.5 x audio duration (cap 60 s). On timeout it SIGKILLs the
  daemon (pid in `~/.pingu/asr/daemon.pid`) and the job falls back to per-job loading (SIGSTOPped daemon, 6.5 s
  note: 19 s total); autostart then brings up a fresh one. A job started while a daemon is loading waits up to
  ~6 s for its socket instead of loading a second model. Temp dirs older than 10 min are swept at job start.
  SIGTERM makes the daemon exit cleanly (socket and pid file removed).
- **Socket** `~/.pingu/asr/asr.sock` (0600). `transcribe.sh` uses it when present (waiting up to 0.2 s for it if a
  daemon is loading) and silently falls back to per-job loading when it is missing, stale or errors, so the daemon
  is never a point of failure. A per-job run overlapping a loading daemon peaks at about 3 GB briefly.
- RAM: about 1.0 GB straight after load, about 1.5 GB after the first job (ONNX arenas), up to about 2 GB after long audio.
- It exits after `PINGU_ASR_IDLE_EXIT` seconds idle (default 900, 0 = never), freeing the RAM.
- A systemd user unit would need: `ExecStart=%h/.pingu/asr/venv/bin/python -I <repo>/scripts/asr/asr-daemon.py`,
  `Environment=PINGU_ASR_IDLE_EXIT=0`, `Restart=on-failure`, and `MemoryMax=3G`. Not installed.

## Levelling quiet notes

`scripts/asr/level.sh <in.m4a> <out.m4a>` runs before transcription (server `PINGU_VOICE_LEVEL_CMD`). Below
-30 LUFS it applies plain gain towards -23 LUFS (at most +30 dB, 80 Hz high-pass, limiter at about -1 dBFS) and
writes the result to `<out>` (temp file in its folder, then rename); `<in>` is never changed. Stdout:
`{"lufs":-45.6,"gainDb":22.6}`; `gainDb` 0 and nothing written when the note is loud enough or silent. An existing
`<out>` is reused. Loudnorm and noise reduction were tried on recorded voice notes and changed no transcript, so it
stays plain gain.
