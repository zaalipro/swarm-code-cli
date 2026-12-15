# scripts/ci/settle_scratch.py
"""pass 89a (D25): before the serve smoke removes its scratch folder on Linux,
ends every process of this smoke that still runs and waits until it has
ended (stdlib only).

    python3 -I scripts/ci/settle_scratch.py SCRATCH_HOME MANIFEST OWNER_RECORD

The background serve is not a child of the smoke, and one still opening its
storage has written neither daemon.json nor instance_owner.json. A process of
this uid is this smoke's when, read through a pidfd opened first and while
that pidfd says it still runs, either
  - its environment (/proc/PID/environ) holds HOME=SCRATCH_HOME, the smoke's
    own mktemp folder, which only processes this smoke started carry; or
  - instance_owner.json (OWNER_RECORD) names its pid, boot id and process
    start (owner_record.ex, process_identity.ex), and daemon.json (MANIFEST),
    when there is one, names the same pid.
Each gets SIGTERM through its pidfd, SIGKILL 30 s later, and the helper waits
until it has ended (10 s more), then looks again for processes started
meanwhile (at most three rounds). Never a numeric kill; it never signals itself
or its parent, and prints neither file nor any environment.

Exit 0: nothing of this smoke runs. 1: something outlived the waits, or this
system has no pidfd or /proc to check with (one sentence on stderr); the
caller then keeps the scratch folder and fails. 2: a usage error.
"""
import json
import os
import select
import signal
import sys
import time

RECORD_BYTES = 65536
ENVIRON_BYTES = 1048576
TERM_WAIT_S = 30
KILL_WAIT_S = 10
ROUNDS = 3


def say(sentence):
    sys.stderr.write("serve_smoke: %s\n" % sentence)


def load(path):
    try:
        with open(path, "rb") as handle:
            raw = handle.read(RECORD_BYTES + 1)
        if len(raw) > RECORD_BYTES:
            return None
        document = json.loads(raw)
    except (OSError, ValueError):
        return None
    return document if isinstance(document, dict) else None


def running(fd):
    ready, _, _ = select.select([fd], [], [], 0)
    return not ready


def has_home(pid, entry):
    try:
        with open("/proc/%d/environ" % pid, "rb") as handle:
            raw = handle.read(ENVIRON_BYTES + 1)
    except OSError:
        return False
    return len(raw) <= ENVIRON_BYTES and entry in raw.split(b"\0")


def owner_pid(manifest_path, owner_path):
    """The pid the owner record names, when daemon.json is absent or agrees."""
    owner = load(owner_path)
    if owner is None:
        return None
    pid = owner.get("pid")
    if type(pid) is not int or pid <= 1:
        return None
    if os.path.lexists(manifest_path):
        manifest = load(manifest_path)
        if manifest is None or manifest.get("pid") != pid:
            return None
    return pid


def owner_matches(pid, owner):
    try:
        with open("/proc/sys/kernel/random/boot_id") as handle:
            boot_id = handle.read().strip()
        with open("/proc/%d/stat" % pid) as handle:
            stat = handle.read()
        start = "linux-proc-start:" + stat.rsplit(")", 1)[1].split()[19]
    except (OSError, IndexError):
        return False
    return owner.get("boot_id") == boot_id and owner.get("process_start_id") == start


def candidates(entry, manifest_path, owner_path, skip):
    """{pid: pidfd} of this smoke's processes that run now."""
    uid = os.getuid()
    found = {}

    def take(pid, verify):
        if pid in skip or pid <= 1 or pid in found:
            return
        try:
            fd = os.pidfd_open(pid)
        except OSError:
            return
        if verify(pid) and running(fd):
            found[pid] = fd
        else:
            os.close(fd)

    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        pid = int(name)
        try:
            if os.stat("/proc/%s" % name).st_uid != uid:
                continue
        except OSError:
            continue
        take(pid, lambda p: has_home(p, entry))
    pid = owner_pid(manifest_path, owner_path)
    if pid is not None:
        owner = load(owner_path) or {}
        take(pid, lambda p: owner_matches(p, owner))
    return found


def end_all(found, sig, seconds):
    """Sends `sig` through each pidfd, then waits up to `seconds` for all of
    them to end. Returns the pids still running."""
    for fd in found.values():
        try:
            signal.pidfd_send_signal(fd, sig)
        except ProcessLookupError:
            pass
    end = time.monotonic() + seconds
    left = {pid: fd for pid, fd in found.items() if running(fd)}
    while left:
        remaining = end - time.monotonic()
        if remaining <= 0:
            break
        select.select(list(left.values()), [], [], remaining)
        left = {pid: fd for pid, fd in left.items() if running(fd)}
    return sorted(left)


def main():
    if len(sys.argv) != 4 or not sys.argv[1]:
        sys.stderr.write("usage: settle_scratch.py SCRATCH_HOME MANIFEST OWNER_RECORD\n")
        return 2
    if not (hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal")
            and os.path.isdir("/proc/self")):
        say("cannot tell whether a process of this smoke still runs here (no pidfd or /proc)")
        return 1
    entry = b"HOME=" + os.fsencode(sys.argv[1])
    skip = {os.getpid(), os.getppid()}
    stopped = 0
    for _ in range(ROUNDS):
        found = {}
        try:
            found = candidates(entry, sys.argv[2], sys.argv[3], skip)
            if not found:
                if stopped:
                    say("stopped %d leftover process(es) of this smoke" % stopped)
                return 0
            stopped += len(found)
            left = end_all(found, signal.SIGTERM, TERM_WAIT_S)
            if left:
                left = end_all({pid: found[pid] for pid in left}, signal.SIGKILL, KILL_WAIT_S)
            if left:
                say("pid %s outlived the smoke" % ", ".join(str(pid) for pid in left))
                return 1
        except OSError:
            say("could not check the processes of this smoke")
            return 1
        finally:
            for fd in found.values():
                os.close(fd)
    say("processes of this smoke kept starting while it stopped them")
    return 1


if __name__ == "__main__":
    sys.exit(main())
