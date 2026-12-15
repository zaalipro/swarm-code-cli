# scripts/ci/bounded.py
"""pass 89a: runs a command with a deadline, for the serve smoke (stdlib only).

    python3 -I scripts/ci/bounded.py SECONDS CMD [ARG...]

The command starts in a session and process group of its own (macOS has no
coreutils timeout). Its exit is watched without reaping it (waitid with
WNOWAIT, else a kqueue exit note), so while it is unreaped its pid and its
group's id cannot be another process's. At the deadline the group gets
SIGTERM, then, once the command has ended or GRACE_S seconds later, SIGKILL:
a wrapper's children (ncode update runs its preflight VM as a child) end with
it. The command is reaped last, and nothing is signalled after that. A
command that ends before the deadline is only reaped: what it left behind in
its group gets no signal (the serve smoke settles its processes itself).

Exit: the command's own status (128 + N after signal N); 124 when it ran out
of time, whatever it then exited with; 128 + N when this helper got SIGTERM,
SIGINT or SIGHUP (the command's group is ended the same way first); 127 when
the command could not start; 2 on a usage error.
"""
import os
import select
import signal
import subprocess
import sys
import time

GRACE_S = 10
POLL_S = 0.05
GOT = []


def caught(signum, _frame):
    if not GOT:
        GOT.append(signum)


def exited(pid, seconds, stop_on_signal):
    """True once the command has exited (left unreaped), False when `seconds`
    passed first or (with stop_on_signal) this helper was signalled."""
    end = time.monotonic() + seconds
    kq = None
    if not hasattr(os, "waitid"):
        kq = select.kqueue()
        note = select.kevent(pid, select.KQ_FILTER_PROC,
                             select.KQ_EV_ADD | select.KQ_EV_ONESHOT, select.KQ_NOTE_EXIT)
    try:
        while True:
            if stop_on_signal and GOT:
                return False
            left = end - time.monotonic()
            if kq is not None:
                # A note registered on a process that has already exited fires
                # at once, so a registration per poll misses nothing.
                if kq.control([note], 1, max(min(left, 0.25), 0)):
                    return True
            elif os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT | os.WNOHANG) is not None:
                return True
            if left <= 0:
                return False
            if kq is None:
                time.sleep(min(POLL_S, left))
    finally:
        if kq is not None:
            kq.close()


def to_group(pid, sig):
    try:
        os.killpg(pid, sig)
    except (ProcessLookupError, PermissionError):
        # No member left to signal (macOS answers EPERM for a group whose only
        # member is the unreaped leader).
        pass


def reap(pid):
    while True:
        try:
            _, status = os.waitpid(pid, 0)
            return os.waitstatus_to_exitcode(status)
        except InterruptedError:
            continue


def main():
    if len(sys.argv) < 3:
        sys.stderr.write("usage: bounded.py SECONDS CMD [ARG...]\n")
        return 2
    try:
        seconds = float(sys.argv[1])
    except ValueError:
        seconds = -1
    if not 0 < seconds <= 86400:
        sys.stderr.write("bounded.py: SECONDS must be a number above 0 and at most 86400\n")
        return 2
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, caught)
    try:
        child = subprocess.Popen(sys.argv[2:], start_new_session=True)
    except OSError:
        sys.stderr.write("bounded.py: could not start %s\n" % sys.argv[2])
        return 127
    pid = child.pid
    if exited(pid, seconds, True):
        code = reap(pid)
        child.returncode = code
        return code if code >= 0 else 128 - code
    # Out of time, or signalled: the command is not reaped yet, so the group
    # is still the one it started.
    to_group(pid, signal.SIGTERM)
    exited(pid, GRACE_S, False)
    to_group(pid, signal.SIGKILL)
    child.returncode = reap(pid)
    return 128 + GOT[0] if GOT else 124


if __name__ == "__main__":
    sys.exit(main())
