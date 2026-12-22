use std::time::{Duration, Instant};
use swarm_terminal_port::guard::{
    SignalPipe, guard_timeout_ms, install, remaining_ms_at, take_winch,
};

#[test]
fn sigwinch_wakes_signal_pipe_poll_immediately() {
    let pipe = SignalPipe::new().unwrap();
    install().unwrap();
    pipe.drain();
    let _ = take_winch();

    let mut pfd = libc::pollfd {
        fd: pipe.read_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    // Without SIGWINCH, poll times out cleanly without spurious wakeups.
    assert_eq!(unsafe { libc::poll(&mut pfd, 1, 10) }, 0);

    let start = Instant::now();
    assert_eq!(unsafe { libc::raise(libc::SIGWINCH) }, 0);
    pfd.revents = 0;
    let ready = unsafe { libc::poll(&mut pfd, 1, 1000) };
    assert!(start.elapsed() < Duration::from_millis(200));
    assert!(ready > 0);
    assert_ne!(pfd.revents & libc::POLLIN, 0);

    pipe.drain();
    assert!(take_winch());
    assert!(!take_winch());
    // After draining, poll stays quiet again.
    pfd.revents = 0;
    assert_eq!(unsafe { libc::poll(&mut pfd, 1, 10) }, 0);
}

#[test]
fn guard_timeout_blocks_when_idle_and_tracks_stopping_deadline() {
    let now = Instant::now();
    assert_eq!(guard_timeout_ms(now, None), -1);
    assert_eq!(guard_timeout_ms(now, Some(now)), 1000);
    let halfway = now.checked_sub(Duration::from_millis(400)).unwrap();
    assert_eq!(guard_timeout_ms(now, Some(halfway)), 600);
    let sub_ms = now.checked_sub(Duration::from_nanos(999_500_000)).unwrap();
    assert_eq!(guard_timeout_ms(now, Some(sub_ms)), 1);
    let past = now.checked_sub(Duration::from_millis(1200)).unwrap();
    assert_eq!(guard_timeout_ms(now, Some(past)), 20);
    assert_eq!(remaining_ms_at(now, past, Duration::from_secs(1)), 0);
}
