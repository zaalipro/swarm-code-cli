# scripts/ci/bridge_signal.py
"""pass 89a: the packaged `ncode bridge` ends with 143 on SIGTERM and 129 on
SIGHUP, and its peer sees the close (stdlib only; r3-rulings R3-12-Q4).

    python3 -I scripts/ci/bridge_signal.py NCODE MANIFEST TERM|HUP

Starts one `NCODE bridge` (HOME and the rest of the environment inherited, so
it reaches the serve whose daemon.json is MANIFEST), writes one complete hello
frame built from MANIFEST's nonce and keeps its stdin open, waits for the
serve's hello_ok (60 s), then sends the signal to that bridge's own pid and
requires end of file on its stdout and the exit code (30 s). It reaps that
bridge on every path and touches no other process. Exit 0 when all of that
held, 1 otherwise (one sentence on stderr, never a traceback: an NCODE that
cannot start, or an error reading the bridge's output, is one sentence too,
T17-F5), 2 on a usage error. It never prints the nonce, the frame or a byte
of the reply.
"""
import json
import os
import select
import signal
import struct
import subprocess
import sys
import time
import uuid

SIGNALS = {"TERM": (signal.SIGTERM, 143), "HUP": (signal.SIGHUP, 129)}
MANIFEST_BYTES = 4096
FRAME_BYTES = 1048576


def fail(sentence):
    sys.stderr.write("bridge_signal.py: %s\n" % sentence)
    return 1


def hello_frame(manifest_path):
    """The hello ServeClient.connect/3 sends, with the manifest's nonce."""
    with open(manifest_path, "rb") as manifest:
        raw = manifest.read(MANIFEST_BYTES + 1)
    if len(raw) > MANIFEST_BYTES:
        return None
    document = json.loads(raw)
    nonce = document.get("nonce") if isinstance(document, dict) else None
    if not isinstance(nonce, str):
        return None
    hello = {
        "v": 1,
        "type": "hello",
        "request_id": str(uuid.uuid4()),
        "nonce": nonce,
        "scope": None,
        "sequence": None,
        "occurred_at": None,
        "body": {"op": "hello", "client": "swarm-code-cli", "body_version": 1},
    }
    body = json.dumps(hello, separators=(",", ":")).encode()
    return struct.pack(">I", len(body)) + body


def read_exact(fd, count, deadline):
    data = b""
    while len(data) < count:
        left = deadline - time.monotonic()
        if left <= 0:
            return None
        ready, _, _ = select.select([fd], [], [], left)
        if not ready:
            return None
        chunk = os.read(fd, count - len(data))
        if not chunk:
            return None
        data += chunk
    return data


def until_eof(fd, deadline):
    while True:
        left = deadline - time.monotonic()
        if left <= 0:
            return False
        ready, _, _ = select.select([fd], [], [], left)
        if not ready:
            return False
        if not os.read(fd, 65536):
            return True


def check(bridge, frame, name, sig, expected):
    try:
        bridge.stdin.write(frame)
        bridge.stdin.flush()
    except OSError:
        return fail("could not write the hello to ncode bridge")
    out = bridge.stdout.fileno()
    header = read_exact(out, 4, time.monotonic() + 60)
    if header is None:
        return fail("ncode bridge sent no reply to the hello within 60 s")
    (length,) = struct.unpack(">I", header)
    if length > FRAME_BYTES:
        return fail("ncode bridge's first reply claims more than 1 MiB")
    reply = read_exact(out, length, time.monotonic() + 10)
    if reply is None:
        return fail("ncode bridge's first reply was cut short")
    try:
        document = json.loads(reply)
    except ValueError:
        document = None
    if not (isinstance(document, dict) and document.get("type") == "hello_ok"):
        return fail("the serve did not answer the hello with hello_ok")
    bridge.send_signal(sig)
    deadline = time.monotonic() + 30
    if not until_eof(out, deadline):
        return fail("ncode bridge's stdout was still open 30 s after SIG%s" % name)
    try:
        code = bridge.wait(timeout=max(deadline - time.monotonic(), 0.1))
    except subprocess.TimeoutExpired:
        return fail("ncode bridge was still running 30 s after SIG%s" % name)
    if code != expected:
        return fail("ncode bridge ended with %d after SIG%s, not %d" % (code, name, expected))
    return 0


def main():
    if len(sys.argv) != 4 or sys.argv[3] not in SIGNALS:
        sys.stderr.write("usage: bridge_signal.py NCODE MANIFEST TERM|HUP\n")
        return 2
    ncode, manifest_path, name = sys.argv[1], sys.argv[2], sys.argv[3]
    sig, expected = SIGNALS[name]
    try:
        frame = hello_frame(manifest_path)
    except (OSError, ValueError):
        frame = None
    if frame is None:
        return fail("could not build a hello from the serve's daemon.json")
    try:
        bridge = subprocess.Popen([ncode, "bridge"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    except (OSError, ValueError):
        return fail("could not start ncode bridge")
    try:
        return check(bridge, frame, name, sig, expected)
    except (OSError, ValueError):
        return fail("could not read what ncode bridge sent")
    finally:
        if bridge.poll() is None:
            bridge.kill()
        bridge.wait()
        for pipe in (bridge.stdin, bridge.stdout):
            try:
                pipe.close()
            except OSError:
                pass


if __name__ == "__main__":
    sys.exit(main())
