//! Supervisor survives writer failure. It reaps the exact writer before emergency
//! restoration; during mode transactions the writer waits for an acknowledgement.
use crate::tty::Tty;
use std::{
    fs::File,
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, FromRawFd, RawFd},
        unix::net::UnixStream,
    },
    sync::atomic::{AtomicI32, AtomicU32, Ordering, compiler_fence},
    time::{Duration, Instant},
};

const BIT_TSTP: u32 = 1;
const BIT_CONT: u32 = 2;
const BIT_WINCH: u32 = 4;
const BIT_CHLD: u32 = 8;
const STOP_GRACE: Duration = Duration::from_secs(1);
const BUFFERED_PARENT_WAIT_MS: libc::c_int = 20;

static SIGNAL_MASK: AtomicU32 = AtomicU32::new(0);
static TERMINATE: AtomicI32 = AtomicI32::new(0);
static SIGNAL_WRITE_FD: AtomicI32 = AtomicI32::new(-1);

/// Non-blocking, close-on-exec self-pipe used by the signal handler to wake
/// `poll()` without polling or lost-wakeup races.
pub struct SignalPipe {
    read_fd: RawFd,
    write_fd: RawFd,
}
impl SignalPipe {
    pub fn new() -> io::Result<Self> {
        let mut fds = [0; 2];
        if unsafe { libc::pipe(fds.as_mut_ptr()) } < 0 {
            return Err(io::Error::last_os_error());
        }
        let pipe = Self {
            read_fd: fds[0],
            write_fd: fds[1],
        };
        for fd in [pipe.read_fd, pipe.write_fd] {
            let fd_flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
            if fd_flags < 0
                || unsafe { libc::fcntl(fd, libc::F_SETFD, fd_flags | libc::FD_CLOEXEC) } < 0
            {
                return Err(io::Error::last_os_error());
            }
            crate::tty::nonblocking(fd)?;
        }
        SIGNAL_WRITE_FD.store(pipe.write_fd, Ordering::SeqCst);
        Ok(pipe)
    }

    pub fn read_fd(&self) -> RawFd {
        self.read_fd
    }

    pub fn drain(&self) {
        let mut buf = [0u8; 64];
        loop {
            let n = unsafe { libc::read(self.read_fd, buf.as_mut_ptr().cast(), buf.len()) };
            if n <= 0 {
                break;
            }
        }
    }
}
impl Drop for SignalPipe {
    fn drop(&mut self) {
        let _ =
            SIGNAL_WRITE_FD.compare_exchange(self.write_fd, -1, Ordering::SeqCst, Ordering::SeqCst);
        compiler_fence(Ordering::SeqCst);
        unsafe {
            libc::close(self.read_fd);
            libc::close(self.write_fd);
        }
    }
}

#[cfg(any(
    target_os = "macos",
    target_os = "ios",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
))]
unsafe fn errno_ptr() -> *mut libc::c_int {
    unsafe { libc::__error() }
}

#[cfg(any(target_os = "linux", target_os = "android"))]
unsafe fn errno_ptr() -> *mut libc::c_int {
    unsafe { libc::__errno_location() }
}

extern "C" fn signal(sig: libc::c_int) {
    let saved_errno = unsafe { *errno_ptr() };
    if matches!(sig, libc::SIGINT | libc::SIGTERM | libc::SIGHUP) {
        TERMINATE.store(sig, Ordering::Relaxed);
    } else if sig == libc::SIGTSTP {
        SIGNAL_MASK.fetch_or(BIT_TSTP, Ordering::Relaxed);
    } else if sig == libc::SIGCONT {
        SIGNAL_MASK.fetch_or(BIT_CONT, Ordering::Relaxed);
    } else if sig == libc::SIGWINCH {
        SIGNAL_MASK.fetch_or(BIT_WINCH, Ordering::Relaxed);
    } else if sig == libc::SIGCHLD {
        SIGNAL_MASK.fetch_or(BIT_CHLD, Ordering::Relaxed);
    }
    compiler_fence(Ordering::Release);
    let fd = SIGNAL_WRITE_FD.load(Ordering::Relaxed);
    if fd >= 0 {
        let byte = 1u8;
        let _ = unsafe { libc::write(fd, (&byte as *const u8).cast(), 1) };
    }
    unsafe { *errno_ptr() = saved_errno };
}

pub fn terminating() -> bool {
    TERMINATE.load(Ordering::Relaxed) != 0
}
pub fn take_signal() -> i32 {
    if SIGNAL_MASK.fetch_and(!BIT_TSTP, Ordering::Relaxed) & BIT_TSTP != 0 {
        libc::SIGTSTP
    } else if SIGNAL_MASK.fetch_and(!BIT_CONT, Ordering::Relaxed) & BIT_CONT != 0 {
        libc::SIGCONT
    } else {
        0
    }
}
pub fn take_winch() -> bool {
    SIGNAL_MASK.fetch_and(!BIT_WINCH, Ordering::Relaxed) & BIT_WINCH != 0
}
fn take_chld() -> bool {
    SIGNAL_MASK.fetch_and(!BIT_CHLD, Ordering::Relaxed) & BIT_CHLD != 0
}

pub fn remaining_ms_at(now: Instant, since: Instant, limit: Duration) -> libc::c_int {
    let elapsed = now.saturating_duration_since(since);
    if elapsed >= limit {
        return 0;
    }
    let left = limit - elapsed;
    left.as_nanos()
        .div_ceil(1_000_000)
        .min(libc::c_int::MAX as u128) as libc::c_int
}

pub fn guard_timeout_ms(now: Instant, stopping: Option<Instant>) -> libc::c_int {
    match stopping {
        Some(t) => {
            let ms = remaining_ms_at(now, t, STOP_GRACE);
            if ms == 0 { BUFFERED_PARENT_WAIT_MS } else { ms }
        }
        None => -1,
    }
}

pub fn install() -> io::Result<()> {
    for sig in [
        libc::SIGINT,
        libc::SIGTERM,
        libc::SIGHUP,
        libc::SIGTSTP,
        libc::SIGCONT,
        libc::SIGWINCH,
        libc::SIGCHLD,
    ] {
        let mut action: libc::sigaction = unsafe { std::mem::zeroed() };
        action.sa_sigaction = signal as *const () as usize;
        unsafe {
            libc::sigemptyset(&mut action.sa_mask);
        }
        if unsafe { libc::sigaction(sig, &action, std::ptr::null_mut()) } < 0 {
            return Err(io::Error::last_os_error());
        }
    }
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
        libc::signal(libc::SIGTTOU, libc::SIG_IGN);
    }
    Ok(())
}
pub fn run(beam_port: bool) -> i32 {
    let sig_pipe = match SignalPipe::new() {
        Ok(pipe) => pipe,
        Err(_) => return 1,
    };
    if install().is_err() {
        return 1;
    }
    let mut tty = match if beam_port {
        Tty::beam_handoff()
    } else {
        Tty::open()
    } {
        Ok(tty) => tty,
        Err(_) => return 1,
    };
    let (mut supervisor, mut writer) = match UnixStream::pair() {
        Ok(pair) => pair,
        Err(_) => return 1,
    };
    // Retain an independent read endpoint for EOF observation while the writer
    // is OS-stopped. The guard never consumes protocol bytes from this endpoint.
    let parent_fd = unsafe { libc::fcntl(0, libc::F_DUPFD_CLOEXEC, 5) };
    if parent_fd < 0 {
        return 1;
    }
    let parent_pipe = unsafe { File::from_raw_fd(parent_fd) };
    let pid = unsafe { libc::fork() };
    if pid < 0 {
        return 1;
    }
    if pid == 0 {
        // Detach the guard's signal pipe before the child installs its own.
        drop(sig_pipe);
        drop(supervisor);
        drop(parent_pipe);
        let code = crate::session::run(&mut writer, tty.file.as_raw_fd());
        // No inherited supervisor destructor or stdio flush after the fork.
        unsafe {
            libc::_exit(code);
        }
    }
    drop(writer);
    // Only the child writes Port responses. The extra parent read endpoint
    // observes EOF without consuming commands or keeping the write end alive.
    unsafe {
        libc::close(0);
        libc::close(1);
    }
    let mut stopping = None;
    let mut status = 0;
    let mut parent_gone = false;
    loop {
        // Drain before inspecting signal atomics or waitpid so a signal arriving
        // after the checks still leaves a byte in the pipe to wake poll().
        sig_pipe.drain();
        let _ = take_chld();
        let waited = unsafe { libc::waitpid(pid, &mut status, libc::WNOHANG) };
        if waited == pid {
            break;
        }
        if waited < 0 && io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
            break;
        }
        let terminal_signal = TERMINATE.swap(0, Ordering::Relaxed);
        if terminal_signal != 0 {
            unsafe {
                libc::kill(pid, terminal_signal);
                libc::kill(pid, libc::SIGCONT);
            }
            stopping.get_or_insert(Instant::now());
        }
        loop {
            let sig = take_signal();
            if sig == 0 {
                break;
            }
            unsafe {
                libc::kill(pid, sig);
            }
        }
        if take_winch() {
            unsafe {
                libc::kill(pid, libc::SIGWINCH);
            }
        }
        let now = Instant::now();
        if stopping.is_some_and(|t| now.duration_since(t) >= STOP_GRACE) {
            unsafe {
                libc::kill(pid, libc::SIGKILL);
            }
        }
        let timeout_ms = guard_timeout_ms(now, stopping);
        let mut polls = [
            libc::pollfd {
                fd: supervisor.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: if parent_gone {
                    -1
                } else {
                    parent_pipe.as_raw_fd()
                },
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: sig_pipe.read_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        if unsafe { libc::poll(polls.as_mut_ptr(), 3, timeout_ms) } <= 0 {
            continue;
        }
        if polls[1].revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0 {
            parent_gone = true;
            unsafe {
                libc::kill(pid, libc::SIGTERM);
                libc::kill(pid, libc::SIGCONT);
            }
            stopping.get_or_insert(Instant::now());
        }
        // Darwin ignores HUP when events=0. Observe POLLIN too, but never
        // read: if only buffered parent data is ready, wait on the guard socket
        // and signal pipe with a bounded timeout so withheld credits cannot
        // turn this into a busy loop or miss parent EOF.
        if polls[0].revents == 0 && polls[2].revents == 0 && !parent_gone {
            let buffered_wait = if timeout_ms < 0 {
                BUFFERED_PARENT_WAIT_MS
            } else {
                timeout_ms.min(BUFFERED_PARENT_WAIT_MS)
            };
            let mut wait_fds = [polls[0], polls[2]];
            unsafe {
                libc::poll(wait_fds.as_mut_ptr(), 2, buffered_wait);
            }
            polls[0].revents = wait_fds[0].revents;
            polls[2].revents = wait_fds[1].revents;
        }
        if polls[0].revents == 0 {
            continue;
        }
        let mut byte = [0];
        match supervisor.read(&mut byte) {
            Ok(1) => {
                // Byte 8 (never a flag) restores; any other byte made only of
                // init flags activates with them.
                let result = match byte[0] {
                    8 => tty.restore(),
                    crate::protocol::GUARD_MOUSE_ON => tty.mouse(true),
                    crate::protocol::GUARD_MOUSE_OFF => tty.mouse(false),
                    crate::protocol::GUARD_KITTY_PUSH => tty.kitty_push(),
                    flags if flags & !crate::protocol::FLAGS == 0 => tty.activate(flags),
                    _ => Err(io::ErrorKind::InvalidData.into()),
                };
                let _ = supervisor.write_all(&[u8::from(result.is_ok())]);
                if result.is_err() {
                    // The paused writer receives the failure and can send the
                    // fixed response. Escalate only if it fails to exit promptly.
                    stopping.get_or_insert(Instant::now());
                }
            }
            Ok(_) => {
                stopping.get_or_insert(Instant::now());
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => (),
            Err(_) => {
                stopping.get_or_insert(Instant::now());
            }
        }
    }
    let restored = tty.restore().is_ok();
    if restored && libc::WIFEXITED(status) {
        libc::WEXITSTATUS(status)
    } else {
        1
    }
}
/// pass73 T9: asks the guard to turn wheel reports on or off.
pub fn mouse(socket: &mut UnixStream, on: bool) -> Result<(), u8> {
    let byte = if on {
        crate::protocol::GUARD_MOUSE_ON
    } else {
        crate::protocol::GUARD_MOUSE_OFF
    };
    socket.write_all(&[byte]).map_err(|_| 6)?;
    let mut ack = [0];
    socket.read_exact(&mut ack).map_err(|_| 6)?;
    if ack[0] == 1 { Ok(()) } else { Err(6) }
}
/// cli020 D2: asks the guard to push the kitty keyboard protocol's
/// disambiguate mode; the guard pops it at every restoration.
pub fn kitty(socket: &mut UnixStream) -> Result<(), u8> {
    socket
        .write_all(&[crate::protocol::GUARD_KITTY_PUSH])
        .map_err(|_| 6)?;
    let mut ack = [0];
    socket.read_exact(&mut ack).map_err(|_| 6)?;
    if ack[0] == 1 { Ok(()) } else { Err(6) }
}
pub fn modes(socket: &mut UnixStream, flags: Option<u8>) -> Result<(), u8> {
    socket.write_all(&[flags.unwrap_or(8)]).map_err(|_| 6)?;
    let mut ack = [0];
    socket.read_exact(&mut ack).map_err(|_| 6)?;
    if ack[0] == 1 { Ok(()) } else { Err(6) }
}
