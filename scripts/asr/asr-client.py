#!/usr/bin/env python3
"""Tiny client for asr-daemon.py: asr-client.py <socket> <16k-mono.wav>. Prints the JSON line.
Exits non-zero on any problem so transcribe.sh can fall back to loading the model itself.

The wait is bounded by audio length (10 s + 0.5 x duration, at most 60 s) so a busy or wedged daemon
cannot push a job past the caller's own timeout. On a timeout the daemon is killed (pid from
daemon.pid next to the socket, checked to really be asr-daemon.py) so the next job does not hit it too.
"""
import json
import os
import signal
import socket
import sys

sock_path, wav = sys.argv[1], sys.argv[2]
duration = os.path.getsize(wav) / 32000  # 16 kHz, 16-bit mono
timeout = min(60.0, 10.0 + 0.5 * duration)


def kill_daemon():
    try:
        pid = int(open(os.path.join(os.path.dirname(sock_path), "daemon.pid")).read().strip())
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            if b"asr-daemon.py" not in f.read():
                return
        os.kill(pid, signal.SIGKILL)  # SIGKILL also works on a SIGSTOPped process
    except (OSError, ValueError):
        pass


s = socket.socket(socket.AF_UNIX)
s.settimeout(timeout)
try:
    s.connect(sock_path)
    s.sendall((wav + "\n").encode())
    line = s.makefile("rb").readline().decode().strip()
except socket.timeout:
    kill_daemon()
    sys.exit(1)
if not line or "error" in json.loads(line):
    sys.exit(1)
print(line)
