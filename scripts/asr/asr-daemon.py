#!/usr/bin/env python3
"""Optional resident ASR server: keeps Parakeet loaded so jobs skip the ~4 s model load.

Single instance (exclusive flock on $PINGU_ASR_DIR/daemon.lock; a second start exits quietly).
Start it with setsid so it is in its own session. Listens on a Unix socket ($PINGU_ASR_DIR/asr.sock, mode 0600). Protocol: the client sends one line
holding the path of a 16 kHz mono 16-bit WAV; the server replies with one line of JSON in the same
shape as transcribe.sh (loadMs is 0) or {"error": "..."}. Jobs are handled one at a time.

Exits by itself after PINGU_ASR_IDLE_EXIT seconds without a job (default 900; 0 = never) so the
~1.5-2 GB of RAM is released when nobody is using it. transcribe.sh falls back to per-job loading
whenever the socket is missing, so exiting is always safe.

Run:  PINGU_ASR_DIR=~/.pingu/asr ~/.pingu/asr/venv/bin/python -I scripts/asr/asr-daemon.py
"""
import fcntl
import json
import os
import signal
import socket
import sys
import time

# transcribe (numpy + sherpa-onnx, ~0.4 s to import) is imported in main() AFTER the lock is taken,
# so the lock is held within milliseconds of the process starting and `--warm` callers see it at once.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
T = None

ASR_DIR = os.environ.get("PINGU_ASR_DIR", os.path.expanduser("~/.pingu/asr"))
SOCK = os.path.join(ASR_DIR, "asr.sock")
LOCK = os.path.join(ASR_DIR, "daemon.lock")
PIDFILE = os.path.join(ASR_DIR, "daemon.pid")
IDLE_EXIT = float(os.environ.get("PINGU_ASR_IDLE_EXIT", "900"))


def handle(conn, rec):
    f = conn.makefile("rwb")
    try:
        path = f.readline().decode(errors="replace").strip()
        t0 = time.perf_counter()
        text = T.transcribe_samples(rec, T.read_wav(path))
        ms = round((time.perf_counter() - t0) * 1000)
        dur = os.path.getsize(path) / 2 / T.SAMPLE_RATE  # 16-bit mono; header bytes are negligible
        out = {"text": text, "durationSec": round(dur, 1), "elapsedMs": ms, "loadMs": 0}
    except Exception as exc:  # noqa: BLE001
        out = {"error": f"{type(exc).__name__}: {exc}"}
    f.write((json.dumps(out, ensure_ascii=False) + "\n").encode())
    f.flush()


def _term(_signum, _frame):
    raise SystemExit(0)  # unwinds through main()'s finally: socket and pid file are removed


def take_lock():
    """Exclusive flock for the daemon's whole life. Retry for ~200 ms: a `--warm` / transcribe.sh
    probe briefly takes the same lock to test it and must not make a starting daemon give up."""
    lock_fd = open(LOCK, "a")
    for _ in range(5):
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return lock_fd
        except OSError:
            time.sleep(0.05)
    return None


def main():
    lock_fd = take_lock()  # keep the reference: closing it would release the lock
    if lock_fd is None:
        return 0  # another daemon is running or starting
    global T
    import transcribe as T  # noqa: E402
    signal.signal(signal.SIGTERM, _term)
    signal.signal(signal.SIGINT, _term)
    with open(PIDFILE, "w") as f:
        f.write(str(os.getpid()))
    srv = None
    try:
        if os.path.exists(SOCK):
            os.unlink(SOCK)  # we own the lock, so any existing socket is stale
        rec = T.make_recognizer(T.default_threads())
        # Bind under a temp name and rename once listening, so a client never sees a socket that
        # refuses connections.
        tmp_sock = SOCK + ".tmp"
        if os.path.exists(tmp_sock):
            os.unlink(tmp_sock)
        srv = socket.socket(socket.AF_UNIX)
        old = os.umask(0o177)
        srv.bind(tmp_sock)
        os.umask(old)
        srv.listen(4)
        os.rename(tmp_sock, SOCK)
        srv.settimeout(5)
        last = time.time()
        print(f"asr-daemon: ready on {SOCK}", file=sys.stderr, flush=True)
        while True:
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                if IDLE_EXIT and time.time() - last > IDLE_EXIT:
                    print("asr-daemon: idle, exiting", file=sys.stderr)
                    return 0
                continue
            with conn:
                conn.settimeout(300)
                try:
                    handle(conn, rec)
                except OSError:
                    pass
            last = time.time()
    finally:
        if srv:
            srv.close()
        for p in (SOCK, SOCK + ".tmp", PIDFILE):
            try:
                os.unlink(p)
            except OSError:
                pass


if __name__ == "__main__":
    sys.exit(main())
