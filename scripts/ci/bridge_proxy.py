# scripts/ci/bridge_proxy.py
"""pass 89a: a stand-in for an ssh forward, for the serve smoke (stdlib only).

    python3 -I scripts/ci/bridge_proxy.py SOCKET NCODE [DEADLINE_S]

Listens on the Unix socket SOCKET (its folder made 0700, the socket 0600) and,
for every client that connects, starts `NCODE bridge` and copies bytes both
ways until either side closes: the path a remote client takes in 89b (a local
socket whose far end is `ssh host ncode bridge`). A client pointed at SOCKET
(HOME whose runtime folder holds it, with a copy of the serve's daemon.json)
therefore runs a real attached turn through bridges. The proxy ends after
DEADLINE_S seconds (default 300) or on SIGTERM, kills every bridge it started
and reaps them within one shared 10 s wait; it exits 1 if a bridge outlived
that wait, else 0. It never parses a frame, so no nonce reaches its output.
On stdout, flushed, it says for connection N: "bridge N started" once the
bridge runs; exactly one timing result, M counted from the accept: "bridge N
replied after M ms" at the bridge's first bytes, "bridge N closed after M ms
with no reply" when the bridge's output ended (or the proxy stopped) before
any byte, or "bridge N failed to start after M ms"; the proxy's stop settles
every result still pending before it exits. Separately, at most once per
bridge, "bridge N forwarded both ways" once a write of the client's bytes to
the bridge's stdin (with its flush) and a sendall of the bridge's bytes to the
client have both succeeded. The bridges' stderr is its own.
"""
import os
import signal
import socket
import subprocess
import sys
import threading
import time

SAY = threading.Lock()


def say(line):
    with SAY:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


class Link:
    """One accepted connection: its number, its timing result, its marker."""

    def __init__(self, number, accepted):
        self.number = number
        self.accepted = accepted
        self.lock = threading.Lock()
        self.settled = False
        self.up = False
        self.down = False
        self.marked = False

    def settle(self, how):
        # Printed under the lock, so whoever settles second (the stop, say)
        # returns only after the first one's line is out.
        with self.lock:
            if self.settled:
                return
            self.settled = True
            ms = int((time.monotonic() - self.accepted) * 1000)
            if how == "replied":
                say("bridge %d replied after %d ms" % (self.number, ms))
            elif how == "failed":
                say("bridge %d failed to start after %d ms" % (self.number, ms))
            else:
                say("bridge %d closed after %d ms with no reply" % (self.number, ms))

    def forwarded(self, direction):
        with self.lock:
            setattr(self, direction, True)
            if self.up and self.down and not self.marked:
                self.marked = True
                say("bridge %d forwarded both ways" % self.number)


def pump(read, write, done):
    try:
        while True:
            data = read(65536)
            if not data:
                break
            write(data)
    except OSError:
        pass
    finally:
        done()


def quietly(action):
    try:
        action()
    except OSError:
        pass


def serve_client(conn, bridge, link):
    def to_bridge(data):
        bridge.stdin.write(data)
        bridge.stdin.flush()
        link.forwarded("up")

    def to_client(data):
        link.settle("replied")
        conn.sendall(data)
        link.forwarded("down")

    up = threading.Thread(
        target=pump, args=(conn.recv, to_bridge, lambda: quietly(bridge.stdin.close)),
        daemon=True)
    down = threading.Thread(
        target=pump,
        args=(lambda n: os.read(bridge.stdout.fileno(), n), to_client,
              lambda: quietly(lambda: conn.shutdown(socket.SHUT_WR))),
        daemon=True)
    up.start()
    down.start()
    down.join()
    link.settle("closed")
    up.join(timeout=5)
    quietly(conn.close)
    try:
        bridge.wait(timeout=10)
    except subprocess.TimeoutExpired:
        bridge.kill()
        bridge.wait()


def main():
    if len(sys.argv) not in (3, 4):
        sys.stderr.write("usage: bridge_proxy.py SOCKET NCODE [DEADLINE_S]\n")
        return 2
    path, ncode = sys.argv[1], sys.argv[2]
    deadline = time.monotonic() + (float(sys.argv[3]) if len(sys.argv) == 4 else 300.0)
    folder = os.path.dirname(path)
    os.makedirs(folder, mode=0o700, exist_ok=True)
    os.chmod(folder, 0o700)
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(path)
    os.chmod(path, 0o600)
    server.listen(8)
    server.settimeout(0.5)
    bridges = []
    links = []
    number = 0
    outlived = 0
    try:
        while not stop.is_set() and time.monotonic() < deadline:
            try:
                conn, _ = server.accept()
            except socket.timeout:
                continue
            link = Link(number + 1, time.monotonic())
            number += 1
            links.append(link)
            conn.settimeout(None)
            # Started here, in the one accepting thread, so the stop below sees
            # every bridge: none can start after it takes the list.
            try:
                bridge = subprocess.Popen(
                    [ncode, "bridge"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            except OSError:
                link.settle("failed")
                quietly(conn.close)
                continue
            bridges.append(bridge)
            say("bridge %d started" % link.number)
            threading.Thread(
                target=serve_client, args=(conn, bridge, link), daemon=True).start()
    finally:
        server.close()
        quietly(lambda: os.unlink(path))
        for bridge in bridges:
            if bridge.poll() is None:
                bridge.kill()
        end = time.monotonic() + 10
        for bridge in bridges:
            try:
                bridge.wait(timeout=max(end - time.monotonic(), 0.01))
            except subprocess.TimeoutExpired:
                outlived += 1
        # Every accepted connection has its one timing result before the exit.
        for link in links:
            link.settle("closed")
    return 1 if outlived else 0


if __name__ == "__main__":
    sys.exit(main())
