#!/usr/bin/env python3
"""Task-owned controlling-PTY tests. Never opens or alters the caller's terminal."""
import fcntl
import json
import os
from pathlib import Path
import re
import select
import signal
import struct
import subprocess
import sys
import termios
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
EXE = ROOT / '_build/terminal-port/debug/swarm-terminal-port'
# pass 89a: releases ship the release build (build_release.sh copies it), so
# every test also runs against it (TerminalPortReleasePTY);
# check_terminal_port.sh builds both.
RELEASE_EXE = ROOT / '_build/terminal-port/release/swarm-terminal-port'
GEN = 7


def packet(body):
    return struct.pack('>I', len(body)) + body


def command(tag, token=1, generation=GEN):
    return packet(struct.pack('>BBQQ', 1, tag, generation, token))


def draw(sequence=1, text=b'X', columns=80, rows=24):
    body = struct.pack('>BBQQHHBBHB', 1, 3, sequence, 42, columns, rows, 0, 0, 1, 0)
    cells = text.ljust(columns * rows, b' ')
    assert len(cells) == columns * rows
    body += struct.pack('>I', len(cells)) + b'\0\0\0'
    for byte in cells:
        body += struct.pack('>HHIB', 1, 0, 1, byte)
    return packet(body)


class Port:
    def __init__(self, flags=7, initialize=True, mode="default", exe=EXE):
        self.master, self.slave = os.openpty()
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))
        self.mode = mode
        self.original_status_flags = fcntl.fcntl(self.slave, fcntl.F_GETFL)
        self.terminal = bytearray()
        self.wire = bytearray()
        meta_read, meta_write = os.pipe()
        release_read, self.release = os.pipe()
        # Keep a task-owned session leader alive after the native guard exits.
        # macOS revokes the slave when its session leader exits, so keep
        # that leader alive and snapshot inside the established session.
        self.process = subprocess.Popen(
            [sys.executable, __file__, '--holder', str(self.slave), str(meta_write), str(release_read), mode,
             str(exe)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            pass_fds=(self.slave, meta_write, release_read))
        os.close(meta_write)
        os.close(release_read)
        self.meta = os.fdopen(meta_read, 'r')
        initial = json.loads(self.meta.readline())
        self.pid = initial['pid']
        self.original = initial['termios']
        self.original[6] = [bytes([b]) if isinstance(b, int) else b for b in self.original[6]]
        self.status = None
        self.writer_pid = None
        self.flags = flags
        if initialize:
            self.send(packet(struct.pack('>BBQB', 1, 1, GEN, flags)))
            ready = self.recv()
            assert ready == struct.pack('>BBQHHB', 1, 16, GEN, 80, 24, flags), ready
            assert termios.tcgetattr(self.slave) != self.original
            listing = subprocess.check_output(['ps', '-axo', 'ppid=,pid='], text=True)
            children = [int(line.split()[1]) for line in listing.splitlines() if line.split()[0] == str(self.pid)]
            assert len(children) == 1, children
            self.writer_pid = children[0]

    def poll(self):
        if self.status is None and select.select([self.meta], [], [], 0)[0]:
            self.status = int(self.meta.readline())
        return self.status

    def terminate(self):
        os.kill(self.pid, signal.SIGTERM)

    def send(self, data):
        self.process.stdin.write(data)
        self.process.stdin.flush()

    def pump(self, timeout=.05):
        for fd in select.select([self.master] + ([] if self.process.stdout.closed else [self.process.stdout]), [], [], timeout)[0]:
            try:
                data = os.read(fd if isinstance(fd, int) else fd.fileno(), 65536)
            except OSError:
                data = b''
            (self.terminal if isinstance(fd, int) else self.wire).extend(data)

    def recv(self, timeout=3):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if len(self.wire) >= 4:
                size = struct.unpack('>I', self.wire[:4])[0]
                assert size <= 262167, size
                if len(self.wire) >= size + 4:
                    result = bytes(self.wire[4:4+size])
                    del self.wire[:4+size]
                    return result
            self.pump()
        raise AssertionError(('response timeout', bytes(self.wire), self.poll()))

    def saturate_terminal(self):
        """Fill only this test's slave output queue until it stays non-writable."""
        flags = fcntl.fcntl(self.slave, fcntl.F_GETFL)
        written = 0
        deadline = time.monotonic() + 2
        block = b'.' * 4096
        try:
            fcntl.fcntl(self.slave, fcntl.F_SETFL, flags | os.O_NONBLOCK)
            while written < 4 * 1024 * 1024 and time.monotonic() < deadline:
                try:
                    written += os.write(self.slave, block)
                except BlockingIOError:
                    if not select.select([], [self.slave], [], .05)[1]:
                        return written
            raise AssertionError('the test PTY did not reach sustained backpressure')
        finally:
            fcntl.fcntl(self.slave, fcntl.F_SETFL, flags)

    def silent(self, duration=.15):
        end = time.monotonic() + duration
        while time.monotonic() < end:
            self.pump(.01)
        assert not self.wire, bytes(self.wire)

    def restored(self):
        end = time.monotonic() + 3
        while self.poll() is None and time.monotonic() < end:
            self.pump()
        assert self.poll() is not None, 'guard did not exit'
        self.pump(0)
        assert termios.tcgetattr(self.slave) == self.original, 'termios not exactly restored'
        if self.mode == 'beam':
            assert fcntl.fcntl(self.slave, fcntl.F_GETFL) == self.original_status_flags, 'descriptor flags not restored'
        assert b'\x1b[?25h' in self.terminal and b'\x1b[?7h' in self.terminal
        if self.flags & 1:
            assert b'\x1b[?1049h' in self.terminal and b'\x1b[?1049l' in self.terminal
        else:
            assert b'\x1b[?1049h' not in self.terminal and b'\x1b[?1049l' not in self.terminal
        children = subprocess.check_output(['ps', '-axo', 'ppid=,pid='], text=True)
        assert not any(line.split()[0] == str(self.pid) for line in children.splitlines())
        if self.writer_pid:
            try:
                os.kill(self.writer_pid, 0)
            except ProcessLookupError:
                pass
            else:
                raise AssertionError('writer survived guard exit')

    def close(self):
        try:
            if self.poll() is None:
                self.terminate()
                self.restored()
        finally:
            if self.poll() is None:
                try:
                    os.kill(self.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            os.close(self.release)
            self.process.wait(timeout=3)
            self.meta.close()
            self.process.stdin.close()
            self.process.stdout.close()
            self.process.stderr.close()
            os.close(self.master)
            os.close(self.slave)


class TerminalPortPTY(unittest.TestCase):
    exe = EXE

    def port(self, *args, **kwargs):
        port = Port(*args, exe=self.exe, **kwargs)
        self.addCleanup(port.close)
        return port

    def test_beam_handoff_without_controlling_terminal(self):
        p = self.port(mode='beam')
        p.send(draw())
        self.assertEqual(p.recv()[1], 18)
        p.send(command(5, 1))
        self.assertEqual(p.recv()[1], 19)
        self.assertEqual(fcntl.fcntl(p.slave, fcntl.F_GETFL), p.original_status_flags)
        p.send(command(6, 2))
        self.assertEqual(p.recv()[1], 16)
        p.send(command(4, 3))
        self.assertEqual(p.recv()[1], 19)
        p.restored()
        killed = self.port(mode='beam')
        os.kill(killed.writer_pid, signal.SIGKILL)
        killed.restored()

    def test_invalid_beam_handoff_never_changes_modes(self):
        for mode in ['beam_bad', 'beam_mismatch']:
            p = self.port(initialize=False, mode=mode)
            end = time.monotonic() + 3
            while p.poll() is None and time.monotonic() < end:
                p.pump(.01)
            self.assertEqual(p.poll(), 1)
            self.assertEqual(termios.tcgetattr(p.slave), p.original)
            self.assertEqual(fcntl.fcntl(p.slave, fcntl.F_GETFL), p.original_status_flags)
            self.assertEqual(p.terminal, b'')

    def test_credit_stall_preserves_split_csi_and_paste_start(self):
        for sequence, payload in [(b'\x1b[A', bytes([0, 0, 4, 0])),
                                  (b'\x1b[200~hello\x1b[201~', bytes([2]) + struct.pack('>I', 5) + b'hello')]:
            marker_len = 3 if sequence == b'\x1b[A' else 6
            for split in range(1, marker_len):
                with self.subTest(sequence=sequence, split=split):
                    p = self.port()
                    os.write(p.master, b'x' + sequence[:split])
                    p.send(command(2, 1))
                    self.assertEqual(p.recv()[-1:], b'x')
                    os.write(p.master, sequence[split:])
                    p.silent(.12)
                    p.send(command(2, 2))
                    self.assertEqual(p.recv(), struct.pack('>BBQQ', 1, 17, GEN, 2) + payload)
                    p.send(command(4, 3))
                    self.assertEqual(p.recv()[1], 19)
                    p.restored()

    def test_parent_eof_reaps_externally_stopped_writer(self):
        p = self.port()
        os.kill(p.pid, signal.SIGTSTP)
        end = time.monotonic() + 3
        while time.monotonic() < end:
            status = subprocess.check_output(['ps', '-o', 'stat=', '-p', str(p.writer_pid)], text=True)
            if 'T' in status:
                break
            p.pump(.01)
        self.assertIn('T', status)
        self.assertEqual(termios.tcgetattr(p.slave), p.original)
        p.process.stdin.close()
        p.restored()

    def test_external_resume_barrier_drains_old_work_and_keeps_input(self):
        p = self.port()
        os.write(p.master, b'ab')
        p.send(command(2, 1))
        self.assertEqual(p.recv()[-1:], b'a')
        os.kill(p.pid, signal.SIGTSTP)
        end = time.monotonic() + 3
        while time.monotonic() < end:
            status = subprocess.check_output(['ps', '-o', 'stat=', '-p', str(p.writer_pid)], text=True)
            if 'T' in status:
                break
            p.pump(.01)
        self.assertIn('T', status)
        p.send(command(2, 2))
        p.send(draw(1))
        os.kill(p.pid, signal.SIGCONT)
        self.assertEqual(p.recv(), struct.pack('>BBQ', 1, 24, GEN))
        self.assertEqual(termios.tcgetattr(p.slave), p.original)
        p.silent()
        p.send(command(6, 3))
        self.assertEqual(p.recv()[1], 16)
        p.send(draw(2))
        self.assertEqual(p.recv()[1], 18)
        p.send(command(2, 4))
        self.assertEqual(p.recv()[-1:], b'b')
        p.send(command(4, 5))
        self.assertEqual(p.recv()[1], 19)
        p.restored()

    def read_wire_only(self, p, seconds):
        # Reads the BEAM side only: the terminal stays undrained meanwhile.
        end = time.monotonic() + seconds
        while time.monotonic() < end and p.poll() is None:
            if select.select([p.process.stdout], [], [], .02)[0]:
                p.wire.extend(os.read(p.process.stdout.fileno(), 65536))

    def test_saturates_terminal_output_with_bounded_nonblocking_writes(self):
        p = self.port()
        written = p.saturate_terminal()
        self.assertGreater(written, 0)
        p.terminate()
        p.restored()

    def test_slow_terminal_delays_the_paint_and_keeps_input(self):
        # cli020 R2: the terminal's reader stops for 1.5 s while a frame is
        # written (a macOS pty holds about 1 KiB). The frame waits instead of
        # failing after 500 ms, Esc typed during the stall is kept, and the
        # session goes on once the terminal reads again.
        p = self.port()
        self.assertGreater(p.saturate_terminal(), 0)
        p.send(draw(text=b'XYZ' * 600))
        self.read_wire_only(p, .75)
        os.write(p.master, b'\x1b')
        self.read_wire_only(p, .75)
        self.assertIsNone(p.poll(), 'a slow terminal ended the port')
        self.assertEqual(bytes(p.wire), b'', 'the port answered before the terminal read the frame')
        os.kill(p.writer_pid, 0)
        self.assertEqual(p.recv(), struct.pack('>BBQQQ', 1, 18, GEN, 1, 42))
        deadline = time.monotonic() + 3
        while b'XYZXYZ' not in p.terminal and time.monotonic() < deadline:
            p.pump(.01)
        self.assertIn(b'XYZXYZ', p.terminal)
        p.send(command(2, 1))
        self.assertEqual(p.recv(), struct.pack('>BBQQBBBB', 1, 17, GEN, 1, 0, 0, 14, 0))
        p.send(draw(2, text=b'after the stall'))
        self.assertEqual(p.recv(), struct.pack('>BBQQQ', 1, 18, GEN, 2, 42))
        p.send(command(4, 2))
        self.assertEqual(p.recv()[1], 19)
        p.restored()

    def test_undrained_terminal_waits_and_termination_restores_within_bounds(self):
        p = self.port()
        self.assertGreater(p.saturate_terminal(), 0)
        p.send(draw())
        # Never drain the terminal during this interval: the output stays
        # saturated through the wait, the termination and guard's final retry.
        # cli020 R2: a terminal that does not read is not a failure by itself;
        # the frame waits (the owner's own deadline decides when to stop).
        self.read_wire_only(p, 1.5)
        self.assertIsNone(p.poll(), 'an undrained terminal ended the port by itself')
        self.assertEqual(bytes(p.wire), b'')
        os.kill(p.writer_pid, 0)
        # The owner's reap (or the guard, when the BEAM is gone) sends SIGTERM:
        # the waiting write ends and restoration stays bounded.
        p.terminate()
        self.read_wire_only(p, 3)
        self.assertIsNotNone(p.poll(), 'guard blocked retrying terminal restoration')
        self.assertNotEqual(p.poll(), 0)
        self.assertEqual(termios.tcgetattr(p.slave), p.original)
        # No paint is claimed: the frame never reached the terminal.
        self.assertNotIn(struct.pack('>BBQ', 1, 18, GEN), bytes(p.wire))
        with self.assertRaises(ProcessLookupError):
            os.kill(p.writer_pid, 0)
        listing = subprocess.check_output(['ps', '-axo', 'ppid=,pid='], text=True)
        self.assertFalse(any(line.split()[0] == str(p.pid) for line in listing.splitlines()))
        # The native guard has exited before any drain. Only now release the
        # capture bytes so the separate test session-holder can close its tty.
        while select.select([p.master], [], [], 0)[0]:
            p.terminal.extend(os.read(p.master, 65536))

    def test_terminal_gone_during_a_waiting_frame_ends_the_port(self):
        # cli020 R2: a terminal that is gone (its master closed) still ends
        # the session at once, with the terminal's modes left to the holder.
        p = self.port()
        self.assertGreater(p.saturate_terminal(), 0)
        p.send(draw())
        self.read_wire_only(p, .5)
        self.assertIsNone(p.poll())
        os.close(p.master)
        p.master = os.open('/dev/null', os.O_RDONLY)
        self.read_wire_only(p, 3)
        self.assertIsNotNone(p.poll(), 'a gone terminal kept the port waiting')
        self.assertNotEqual(p.poll(), 0)
        self.assertNotIn(struct.pack('>BBQ', 1, 18, GEN), bytes(p.wire))
        with self.assertRaises(ProcessLookupError):
            os.kill(p.writer_pid, 0)

    def test_copy_writes_osc52_and_opt_in_wheel_reports(self):
        # pass70 B10: clipboard text leaves as OSC 52 between frames; with the
        # mouse flag the wheel arrives as a payload-6 event and clicks vanish.
        p = self.port(flags=7 | 16)
        self.assertIn(b'\x1b[?1000h\x1b[?1006h', p.terminal)
        text = 'hi\n\tthere'.encode()
        p.send(packet(struct.pack('>BBQQI', 1, 7, GEN, 1, len(text)) + text))
        end = time.monotonic() + 3
        while b'\x1b]52;c;aGkKCXRoZXJl\x07' not in p.terminal and time.monotonic() < end:
            p.pump()
        self.assertIn(b'\x1b]52;c;aGkKCXRoZXJl\x07', p.terminal)
        os.write(p.master, b'\x1b[<0;5;6M\x1b[<0;5;6m\x1b[<65;12;3M')
        p.send(command(2, 2))
        self.assertEqual(p.recv(), struct.pack('>BBQQBBBHH', 1, 17, GEN, 2, 6, 1, 0, 11, 2))
        p.send(command(4, 3))
        self.assertEqual(p.recv()[1], 19)
        p.restored()
        self.assertIn(b'\x1b[?1006l', p.terminal)

    def test_mouse_command_turns_wheel_reports_on_and_off_live(self):
        # pass73 T9: `/mouse on|off` without a new init. Tag 8 writes only
        # the SGR mouse modes, the wheel decodes while they are on, and the
        # restoration still turns them off.
        p = self.port(flags=7)
        self.assertNotIn(b'\x1b[?1000h', p.terminal)
        mark = len(p.terminal)
        p.send(packet(struct.pack('>BBQQB', 1, 8, GEN, 1, 1)))
        end = time.monotonic() + 3
        while b'\x1b[?1000h\x1b[?1006h' not in p.terminal[mark:] and time.monotonic() < end:
            p.pump()
        self.assertIn(b'\x1b[?1000h\x1b[?1006h', p.terminal[mark:])
        self.assertNotIn(b'\x1b[?1049h', p.terminal[mark:])
        os.write(p.master, b'\x1b[<64;3;4M')
        p.send(command(2, 2))
        self.assertEqual(p.recv(), struct.pack('>BBQQBBBHH', 1, 17, GEN, 2, 6, 0, 0, 2, 3))
        mark = len(p.terminal)
        p.send(packet(struct.pack('>BBQQB', 1, 8, GEN, 3, 0)))
        end = time.monotonic() + 3
        while b'\x1b[?1006l' not in p.terminal[mark:] and time.monotonic() < end:
            p.pump()
        self.assertIn(b'\x1b[?1000l', p.terminal[mark:])
        self.assertIn(b'\x1b[?1006l', p.terminal[mark:])
        p.send(command(4, 4))
        self.assertEqual(p.recv()[1], 19)
        p.restored()

    def test_draw_credit_paste_escape_and_shutdown(self):
        p = self.port()
        p.send(draw(text=b'XYZ'))
        self.assertEqual(p.recv(), struct.pack('>BBQQQ', 1, 18, GEN, 1, 42))
        self.assertIn(b'X', p.terminal)
        os.write(p.master, b'ab\x1b[200~hello\nworld\x1b[201~\x1b')
        p.silent()
        for token, value in [(1, b'a'), (2, b'b')]:
            p.send(command(2, token))
            self.assertEqual(p.recv(), struct.pack('>BBQQBBB H', 1, 17, GEN, token, 1, 0, 0, 1) + value)
            p.silent()
        p.send(command(2, 3))
        self.assertEqual(p.recv(), struct.pack('>BBQQBI', 1, 17, GEN, 3, 2, 11) + b'hello\nworld')
        p.send(command(2, 4))
        self.assertEqual(p.recv(), struct.pack('>BBQQBBBB', 1, 17, GEN, 4, 0, 0, 14, 0))
        p.send(command(4, 5))
        self.assertEqual(p.recv(), struct.pack('>BBQQB', 1, 19, GEN, 5, 0))
        p.restored()

    def test_no_alt_resize_suspend_resume_full_paint(self):
        p = self.port(flags=6)
        os.write(p.slave, b'SCROLLBACK_SENTINEL\r\n' + b'\r\n' * 24)
        for cycle in range(3):
            base = cycle * 4
            fcntl.ioctl(p.slave, termios.TIOCSWINSZ, struct.pack('HHHH', 25 + cycle, 90 + cycle, 0, 0))
            p.silent(.2)
            p.send(command(2, base + 1))
            self.assertEqual(p.recv(), struct.pack('>BBQQHH', 1, 20, GEN, base + 1, 90 + cycle, 25 + cycle))
            p.send(draw(base + 1, columns=90 + cycle, rows=25 + cycle))
            self.assertEqual(p.recv()[1], 18)
            p.send(command(5, base + 2))
            self.assertEqual(p.recv(), struct.pack('>BBQQB', 1, 19, GEN, base + 2, 1))
            self.assertEqual(termios.tcgetattr(p.slave), p.original)
            p.send(command(6, base + 3))
            self.assertEqual(p.recv()[1], 16)
            before = len(p.terminal)
            p.send(draw(base + 2, columns=90 + cycle, rows=25 + cycle))
            self.assertEqual(p.recv()[1], 18)
            self.assertIn(b'X', p.terminal[before:])
        p.send(command(4, 13))
        self.assertEqual(p.recv()[1], 19)
        p.restored()
        self.assertIn(b'SCROLLBACK_SENTINEL', p.terminal)
        self.assertNotIn(b'\x1b[2J', p.terminal)
        self.assertNotIn(b'\x1b[3J', p.terminal)

    def test_partial_header_eof_and_fragmented_body_signal(self):
        p = self.port()
        p.send(b'\x00\x00')
        p.process.stdin.close()
        p.restored()
        q = self.port()
        q.send(struct.pack('>I', 33554432) + b'\x01')
        q.terminate()
        q.restored()

    def test_protocol_rejections_restore(self):
        cases = [struct.pack('>I', 33554433), command(2, 1, GEN + 1),
                 command(2, 1) + command(2, 2), command(2, 2) + command(5, 1),
                 draw(1) + draw(1)]
        for data in cases:
            with self.subTest(data=data[:20]):
                p = self.port()
                p.send(data)
                response = p.recv()
                if response[1] == 18:
                    response = p.recv()
                self.assertEqual(response, struct.pack('>BBQB', 1, 21, GEN, 1))
                p.restored()

    def test_fragmented_frame_and_initialization_failure(self):
        p = self.port()
        for byte in draw():
            p.send(bytes([byte]))
        self.assertEqual(p.recv()[1], 18)
        p.send(command(4, 1))
        self.assertEqual(p.recv()[1], 19)
        p.restored()
        q = self.port(initialize=False)
        fcntl.ioctl(q.slave, termios.TIOCSWINSZ, struct.pack('HHHH', 0, 0, 0, 0))
        q.send(packet(struct.pack('>BBQB', 1, 1, GEN, 7)))
        self.assertEqual(q.recv(), struct.pack('>BBQB', 1, 21, GEN, 2))
        q.restored()

    def test_external_suspend_resume_and_broken_output(self):
        p = self.port()
        os.kill(p.pid, signal.SIGTSTP)
        end = time.monotonic() + 3
        while termios.tcgetattr(p.slave) != p.original and time.monotonic() < end:
            p.pump(.01)
        self.assertEqual(termios.tcgetattr(p.slave), p.original)
        os.kill(p.pid, signal.SIGCONT)
        self.assertEqual(p.recv()[1], 24)
        p.send(command(6, 1))
        self.assertEqual(p.recv()[1], 16)
        p.send(draw())
        self.assertEqual(p.recv()[1], 18)
        p.process.stdout.close()
        p.send(draw(2))
        p.restored()

    def test_resize_between_ready_and_draw_skips_without_output(self):
        p = self.port(flags=0)
        p.pump(0)
        before = bytes(p.terminal)
        fcntl.ioctl(p.slave, termios.TIOCSWINSZ, struct.pack('HHHH', 20, 70, 0, 0))
        p.send(draw())
        self.assertEqual(p.recv(), struct.pack('>BBQQQ', 1, 23, GEN, 1, 42))
        p.pump(0)
        self.assertEqual(bytes(p.terminal), before)
        p.send(command(2, 1))
        self.assertEqual(p.recv(), struct.pack('>BBQQHH', 1, 20, GEN, 1, 70, 20))
        p.send(draw(2, columns=70, rows=20))
        self.assertEqual(p.recv(), struct.pack('>BBQQQ', 1, 18, GEN, 2, 42))
        self.assertIn(b'X', p.terminal[len(before):])
        p.send(command(4, 2))
        self.assertEqual(p.recv()[1], 19)
        p.restored()

    # ------------------------------------------------------------ cli020 D

    def wait_terminal(self, p, needle, mark=0):
        end = time.monotonic() + 3
        while needle not in p.terminal[mark:] and time.monotonic() < end:
            p.pump()
        self.assertIn(needle, p.terminal[mark:])

    def test_kitty_probe_unanswered_still_starts_without_enhanced_keys(self):
        # cli020 D2: a terminal that never answers the probe starts after the
        # 500 ms wait, with no enhanced-keys bit and nothing pushed.
        start = time.monotonic()
        p = self.port(flags=7)
        self.assertLess(time.monotonic() - start, 3)
        self.assertIn(b'\x1b[?u\x1b[c', p.terminal)
        self.assertNotIn(b'\x1b[>1u', p.terminal)
        p.send(command(4, 1))
        self.assertEqual(p.recv()[1], 19)
        p.restored()
        self.assertNotIn(b'\x1b[<u', p.terminal)

    def test_kitty_answer_pushes_disambiguate_and_restoration_pops_it(self):
        # cli020 D2: `CSI ? 0 u` then DA1: Ready carries bit 128, `CSI > 1 u`
        # is pushed, typeahead stays, Ctrl-C (CSI 99;5 u) still decodes twice,
        # and the restoration pops the mode before anything else.
        p = self.port(flags=7, initialize=False)
        p.flags = 7
        p.send(packet(struct.pack('>BBQB', 1, 1, GEN, 7)))
        self.wait_terminal(p, b'\x1b[?u\x1b[c')
        os.write(p.master, b'a\x1b[?0u\x1b[?62;22c')
        ready = p.recv()
        self.assertEqual(ready, struct.pack('>BBQHHB', 1, 16, GEN, 80, 24, 7 | 128))
        self.wait_terminal(p, b'\x1b[>1u')
        p.send(command(2, 1))
        self.assertEqual(p.recv(), struct.pack('>BBQQBBB H', 1, 17, GEN, 1, 1, 0, 0, 1) + b'a')
        os.write(p.master, b'\x1b[99;5u')
        p.send(command(2, 2))
        self.assertEqual(p.recv(), struct.pack('>BBQQBBB H', 1, 17, GEN, 2, 1, 0, 2, 1) + b'c')
        os.write(p.master, b'\x1b[99;5u')
        p.send(command(2, 3))
        self.assertEqual(p.recv(), struct.pack('>BBQQBBB H', 1, 17, GEN, 3, 1, 0, 2, 1) + b'c')
        os.write(p.master, b'\x1b[13;2u')
        p.send(command(2, 4))
        self.assertEqual(p.recv(), struct.pack('>BBQQBBBB', 1, 17, GEN, 4, 0, 0, 1, 1))
        mark = len(p.terminal)
        p.send(command(4, 5))
        self.assertEqual(p.recv()[1], 19)
        p.restored()
        tail = bytes(p.terminal[mark:])
        self.assertIn(b'\x1b[<u', tail)
        self.assertLess(tail.index(b'\x1b[<u'), tail.index(b'\x1b[?1049l'))

    def test_notify_writes_bell_osc9_and_title_and_restores_the_title(self):
        # cli020 D3: tag 9 between frames; the title is saved before the
        # first one and restored at exit.
        p = self.port(flags=7)
        def notify(token, kind, text):
            p.send(packet(struct.pack('>BBQQBH', 1, 9, GEN, token, kind, len(text)) + text))
        notify(1, 2, 'ncode · demo'.encode())
        self.wait_terminal(p, '\x1b[22;2t\x1b]2;ncode · demo\x07'.encode())
        notify(2, 1, b'ncode: demo finished')
        self.wait_terminal(p, b'\x1b]9;ncode: demo finished\x07')
        mark = len(p.terminal)
        notify(3, 0, b'')
        self.wait_terminal(p, b'\x07', mark)
        mark = len(p.terminal)
        p.send(command(4, 4))
        self.assertEqual(p.recv()[1], 19)
        p.restored()
        self.assertIn(b'\x1b[23;2t', p.terminal[mark:])

    def test_notify_with_a_control_byte_is_a_protocol_error(self):
        p = self.port(flags=7)
        text = b'a\x1bb'
        p.send(packet(struct.pack('>BBQQBH', 1, 9, GEN, 1, 2, len(text)) + text))
        self.assertEqual(p.recv(), struct.pack('>BBQB', 1, 21, GEN, 1))
        p.restored()
        self.assertNotIn(b'\x1b]2;a', p.terminal)

    def test_default_activation_uses_alternate_scroll_and_bursts_scroll(self):
        # cli020 D5: no mouse reports by default; `?1007h` makes the wheel
        # arrows, and a burst of them in one read is one Scroll event.
        p = self.port(flags=7)
        self.assertIn(b'\x1b[?1007h', p.terminal)
        self.assertNotIn(b'\x1b[?1000h', p.terminal)
        os.write(p.master, b'\x1b[A\x1b[A\x1b[A')
        p.send(command(2, 1))
        self.assertEqual(p.recv(), struct.pack('>BBQQBBB', 1, 17, GEN, 1, 7, 1, 3))
        os.write(p.master, b'\x1b[B')
        p.send(command(2, 2))
        self.assertEqual(p.recv(), struct.pack('>BBQQBBBB', 1, 17, GEN, 2, 0, 0, 5, 0))
        p.send(command(4, 3))
        self.assertEqual(p.recv()[1], 19)
        p.restored()
        # The terminal's own wheel mode is saved before it is changed and put
        # back at the end. It is never switched off: a terminal that does not
        # know save and restore (Alacritty) has it on by itself.
        self.assertEqual(self.wheel(p), b'shr')
        self.assertLess(p.terminal.index(b'\x1b[?1007r'), p.terminal.index(b'\x1b[?1049l'))

    @staticmethod
    def wheel(p):
        """What was done to the alternate scroll mode, in order: s, h, l, r."""
        return b''.join(re.findall(rb'\x1b\[\?1007([a-z])', bytes(p.terminal)))

    def test_wheel_mode_is_saved_once_and_put_back_on_every_way_out(self):
        def mouse(p, token, on):
            done = b'\x1b[?1000h' if on else b'\x1b[?1006l'
            mark = len(p.terminal)
            p.send(packet(struct.pack('>BBQQB', 1, 8, GEN, token, on)))
            self.wait_terminal(p, done, mark)

        # Wheel reports on and off in a session: nothing is saved twice.
        p = self.port(flags=7)
        for token, on in [(1, 1), (2, 0), (3, 1), (4, 0), (5, 1)]:
            mouse(p, token, on)
        p.send(command(4, 6))
        self.assertEqual(p.recv()[1], 19)
        p.restored()
        self.assertRegex(self.wheel(p), rb'^sh+r$')

        # Reports from the start: the mode is not touched until they go off.
        p = self.port(flags=7 | 16)
        self.assertEqual(self.wheel(p), b'')
        mouse(p, 1, 0)
        self.assertEqual(self.wheel(p), b'sh')
        p.send(command(4, 2))
        self.assertEqual(p.recv()[1], 19)
        p.restored()
        self.assertEqual(self.wheel(p), b'shr')
        for flags in [7 | 16, 6]:
            p = self.port(flags=flags)
            p.send(command(4, 1))
            self.assertEqual(p.recv()[1], 19)
            p.restored()
            self.assertEqual(self.wheel(p), b'')

        # An editor between suspend and resume has the terminal's own mode.
        p = self.port(flags=7)
        p.send(command(5, 1))
        self.assertEqual(p.recv()[1], 19)
        self.assertEqual(self.wheel(p), b'shr')
        p.send(command(6, 2))
        self.assertEqual(p.recv()[1], 16)
        self.assertEqual(self.wheel(p), b'shrsh')
        p.send(command(4, 3))
        self.assertEqual(p.recv()[1], 19)
        p.restored()
        self.assertEqual(self.wheel(p), b'shrshr')

        # A signal, an owner that is gone and a killed writer: the guard does it.
        p = self.port(flags=7)
        os.kill(p.pid, signal.SIGTERM)
        p.restored()
        self.assertEqual(self.wheel(p), b'shr')
        p = self.port(flags=7)
        p.process.stdin.close()
        p.restored()
        self.assertEqual(self.wheel(p), b'shr')
        p = self.port(flags=7)
        listing = subprocess.check_output(['ps', '-axo', 'ppid=,pid='], text=True)
        [writer] = [int(line.split()[1]) for line in listing.splitlines() if line.split()[0] == str(p.pid)]
        os.kill(writer, signal.SIGKILL)
        p.restored()
        self.assertEqual(self.wheel(p), b'shr')

    def test_keypad_enter_and_digits_reach_the_owner(self):
        p = self.port(flags=7)
        os.write(p.master, b'\x1b[57400u\x1b[57414u\x1b[57414;2u')
        p.send(command(2, 1))
        self.assertEqual(p.recv(), struct.pack('>BBQQBBB H', 1, 17, GEN, 1, 1, 0, 0, 1) + b'1')
        p.send(command(2, 2))
        self.assertEqual(p.recv(), struct.pack('>BBQQBBBB', 1, 17, GEN, 2, 0, 0, 1, 0))
        p.send(command(2, 3))
        self.assertEqual(p.recv(), struct.pack('>BBQQBBBB', 1, 17, GEN, 3, 0, 0, 1, 1))
        p.send(command(4, 4))
        self.assertEqual(p.recv()[1], 19)
        p.restored()

    def test_redraw_repaints_every_cell(self):
        # cli020 D11: tag 10 forgets the painted screen, so an identical
        # frame is painted again in full.
        p = self.port(flags=7)
        p.send(draw(1, text=b'QWERTY'))
        self.assertEqual(p.recv()[1], 18)
        mark = len(p.terminal)
        p.send(draw(2, text=b'QWERTY'))
        self.assertEqual(p.recv()[1], 18)
        self.assertNotIn(b'QWERTY', p.terminal[mark:])
        p.send(command(10, 1))
        mark = len(p.terminal)
        p.send(draw(3, text=b'QWERTY'))
        self.assertEqual(p.recv()[1], 18)
        self.assertIn(b'QWERTY', p.terminal[mark:])
        p.send(command(4, 2))
        self.assertEqual(p.recv()[1], 19)
        p.restored()

    def test_parent_eof_and_signals_and_killed_writer(self):
        p = self.port()
        p.process.stdin.close()
        p.restored()
        for sig in [signal.SIGINT, signal.SIGTERM, signal.SIGHUP]:
            q = self.port()
            os.kill(q.pid, sig)
            q.restored()
        r = self.port()
        listing = subprocess.check_output(['ps', '-axo', 'ppid=,pid='], text=True)
        children = [int(line.split()[1]) for line in listing.splitlines() if line.split()[0] == str(r.pid)]
        self.assertEqual(len(children), 1)
        os.kill(children[0], signal.SIGKILL)
        r.restored()
        with self.assertRaises(ProcessLookupError):
            os.kill(children[0], 0)


class TerminalPortReleasePTY(TerminalPortPTY):
    """pass 89a: the same tests against the release build that releases ship."""
    exe = RELEASE_EXE


def holder():
    slave, meta, release = map(int, sys.argv[2:5])
    mode = sys.argv[5]
    exe = sys.argv[6]
    os.setsid()
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
    original = termios.tcgetattr(slave)
    original[6] = [b[0] if isinstance(b, bytes) else b for b in original[6]]
    if mode == 'default':
        child = subprocess.Popen([exe])
    else:
        terminal = fcntl.fcntl(slave, fcntl.F_DUPFD_CLOEXEC, 10)
        source = fcntl.fcntl(0, fcntl.F_DUPFD_CLOEXEC, 10)
        sink = fcntl.fcntl(1, fcntl.F_DUPFD_CLOEXEC, 10)
        os.dup2(source, 3)
        os.dup2(sink, 4)
        wrong = os.openpty() if mode == 'beam_mismatch' else None
        def handoff():
            os.setsid()  # OTP's spawn child also has no controlling tty.
            if mode != 'beam_bad':
                os.dup2(terminal, 0)
            os.dup2(wrong[1] if wrong else terminal, 1)
        inherited = (3, 4, terminal) + ((wrong[1],) if wrong else ())
        child = subprocess.Popen([exe, '--beam-port'], pass_fds=inherited, preexec_fn=handoff)
        for descriptor in [source, sink, 3, 4, terminal] + (list(wrong) if wrong else []):
            os.close(descriptor)
    # cli020 R2: a test may hang up the terminal (close its master); the
    # holder reports the port's exit instead of dying of SIGHUP. Set after
    # the spawn, so the port keeps its own SIGHUP handling.
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    os.write(meta, (json.dumps({'pid': child.pid, 'termios': original}) + '\n').encode())
    os.close(0)
    os.close(1)
    code = child.wait()
    os.write(meta, (str(code) + '\n').encode())
    os.read(release, 1)


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--holder':
        holder()
    else:
        unittest.main()
