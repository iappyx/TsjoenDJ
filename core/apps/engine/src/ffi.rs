//! The few system calls the engine process makes itself. All `unsafe` code of this program.
use std::{
    os::{fd::AsRawFd, unix::net::UnixStream},
    sync::atomic::{AtomicBool, Ordering},
};

static TERMINATED: AtomicBool = AtomicBool::new(false);

extern "C" fn on_terminate(_: libc::c_int) {
    // Only an atomic store: safe in a signal handler.
    TERMINATED.store(true, Ordering::Release);
}

/// From now on, a polite request to stop (SIGTERM, as at log-out) is noted instead of ending
/// the process at once, so the set log and the recording are written to the end.
pub fn catch_terminate() {
    let handler = on_terminate as extern "C" fn(libc::c_int);
    // SAFETY: the handler only stores to an atomic, which is async-signal-safe.
    unsafe { libc::signal(libc::SIGTERM, handler as libc::sighandler_t) };
}

/// True once a request to stop arrived.
pub fn terminated() -> bool {
    TERMINATED.load(Ordering::Acquire)
}

/// True when the other end of the connection runs as the same user as this process.
pub fn same_user(stream: &UnixStream) -> bool {
    let (mut uid, mut gid) = (0, 0);
    // SAFETY: a valid socket and two valid places for the answer.
    let ok = unsafe { libc::getpeereid(stream.as_raw_fd(), &raw mut uid, &raw mut gid) } == 0;
    // SAFETY: no arguments, cannot fail.
    ok && uid == unsafe { libc::geteuid() }
}
