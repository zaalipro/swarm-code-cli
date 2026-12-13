# scripts/ci/pty_run.py
"""pass 89a: runs a command on a fresh pseudo-terminal, copies what it writes
to stdout and exits with its exit code (128 + N after signal N).

    python3 -I scripts/ci/pty_run.py CMD [ARG...]

A portable stand-in for `script -q /dev/null CMD...`: BSD script (macOS) takes
the command after the file, util-linux script (Linux) wants `-c "CMD"`, so
launcher_test's full-screen checks failed on Linux. Stdin is never read.

One deadline, PTY_RUN_DEADLINE_S seconds (default 30), covers the output and
the exit: past it the command's whole session is killed and reaped and the
exit code is 124. The exit status is read only after the output has ended
(EOF or EIO), so a command that exits 0 while a descendant keeps the
pseudo-terminal open past the deadline is a timeout, not a success. The pseudo-terminal is closed and the command reaped on
every path (end of output, the deadline, an error writing stdout, an
interruption). 127: the command could not start; 2: a usage error.
"""
import errno
import os
import pty
import select
import signal
import sys
import time


def deadline_seconds():
    try:
        seconds = float(os.environ.get("PTY_RUN_DEADLINE_S", "30"))
    except ValueError:
        return None
    return seconds if 0 < seconds <= 3600 else None


def copy(fd, deadline):
    """True at the end of output (EOF or EIO), False when the deadline came first."""
    out = sys.stdout.buffer
    while True:
        left = deadline - time.monotonic()
        if left <= 0:
            return False
        ready, _, _ = select.select([fd], [], [], left)
        if not ready:
            return False
        try:
            data = os.read(fd, 65536)
        except OSError as error:
            if error.errno == errno.EIO:  # Linux: the terminal's last writer has gone
                return True
            raise
        if not data:
            return True
        out.write(data)
        out.flush()


def wait_until(pid, deadline):
    """The child's status, or None once the deadline has passed. The deadline
    is checked before each poll; a status a poll did reap is always returned,
    since a reaped child's group must never be signalled."""
    while time.monotonic() < deadline:
        done, status = os.waitpid(pid, os.WNOHANG)
        if done:
            return status
        time.sleep(0.05)
    return None


def end(pid):
    try:
        os.killpg(pid, signal.SIGKILL)  # pty.fork made the command a session leader
    except OSError:
        pass
    try:
        os.waitpid(pid, 0)
    except ChildProcessError:
        pass


def main():
    if len(sys.argv) < 2:
        sys.stderr.write("usage: pty_run.py CMD [ARG...]\n")
        return 2
    seconds = deadline_seconds()
    if seconds is None:
        sys.stderr.write("pty_run.py: PTY_RUN_DEADLINE_S must be a number above 0 and at most 3600\n")
        return 2
    deadline = time.monotonic() + seconds
    pid, fd = pty.fork()
    if pid == 0:
        try:
            os.execvp(sys.argv[1], sys.argv[1:])
        finally:
            os._exit(127)
    status = None
    try:
        # Only after the output has really ended is the status read: at the
        # deadline status stays None, so the group is killed and 124 returned.
        if copy(fd, deadline):
            status = wait_until(pid, deadline)
    finally:
        os.close(fd)
        if status is None:
            end(pid)
    if status is None:
        sys.stderr.write("pty_run.py: the command ran past %g s\n" % seconds)
        return 124
    code = os.waitstatus_to_exitcode(status)
    return code if code >= 0 else 128 - code


if __name__ == "__main__":
    sys.exit(main())
