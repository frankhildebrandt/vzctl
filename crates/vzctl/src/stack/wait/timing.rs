//! One monotonic budget for validation, polling, blocking I/O and retries.
use crate::exit::{EXIT_INTERRUPTED, EXIT_OPERATION, EXIT_TIMEOUT};
use crate::failure::Failure;
use std::io;
use std::process::{Command, Output, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc};
use std::thread;
use std::time::{Duration, Instant};

pub(super) trait Clock {
    fn elapsed(&self) -> Duration;
    fn interrupted(&self) -> bool;
    fn sleep(&self, duration: Duration);
}

#[derive(Clone)]
pub(super) struct SystemClock {
    start: Instant,
    interrupted: Arc<AtomicBool>,
}

impl Clock for SystemClock {
    fn elapsed(&self) -> Duration {
        self.start.elapsed()
    }

    fn interrupted(&self) -> bool {
        self.interrupted.load(Ordering::Acquire)
    }

    fn sleep(&self, duration: Duration) {
        thread::park_timeout(duration);
    }
}

#[derive(Clone)]
pub(super) struct Budget<C = SystemClock> {
    pub(super) clock: C,
    pub(super) timeout: Duration,
}

impl<C: Clock> Budget<C> {
    pub(super) fn remaining(&self) -> Result<Duration, Failure> {
        if self.clock.interrupted() {
            return Err(Failure::new(EXIT_INTERRUPTED, "stack wait interrupted"));
        }
        let remaining = self.timeout.saturating_sub(self.clock.elapsed());
        if remaining.is_zero() {
            return Err(Failure::new(EXIT_TIMEOUT, "stack wait timed out"));
        }
        Ok(remaining)
    }
}

impl Budget {
    pub(super) fn start(start: Instant, timeout: Duration) -> Result<Self, Failure> {
        let interrupted = Arc::new(AtomicBool::new(false));
        let flag = interrupted.clone();
        let caller = thread::current();
        ctrlc::set_handler(move || {
            flag.store(true, Ordering::Release);
            caller.unpark();
        })
        .map_err(|_| Failure::new(EXIT_OPERATION, "cannot install Ctrl-C handler"))?;
        Ok(Self {
            clock: SystemClock { start, interrupted },
            timeout,
        })
    }

    /// Some reads (notably system name resolution and UnixStream::connect)
    /// have no cancellable std API. Bound the caller's wait independently.
    /// Only read-only, in-process work runs here, never a subprocess. There
    /// is at most one outstanding call when the CLI exits and closes its FDs.
    pub(super) fn blocking<T: Send + 'static>(
        &self,
        work: impl FnOnce(Self) -> Result<T, Failure> + Send + 'static,
    ) -> Result<T, Failure> {
        self.remaining()?;
        let (send, receive) = mpsc::channel();
        let budget = self.clone();
        let failure = || Failure::new(EXIT_OPERATION, "stack wait worker unavailable");
        thread::Builder::new()
            .spawn(move || {
                let _ = send.send(work(budget));
            })
            .map_err(|_| failure())?;
        loop {
            let interval = self.remaining()?.min(Duration::from_millis(25));
            match receive.recv_timeout(interval) {
                Ok(result) => {
                    self.remaining()?;
                    return result;
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => return Err(failure()),
                Err(mpsc::RecvTimeoutError::Timeout) => {}
            }
        }
    }

    /// curl writes only its three-digit HTTP code to stdout. Own the child on
    /// the waiting thread so a timeout or Ctrl-C always kills and reaps it.
    pub(super) fn curl(&self, command: &mut Command) -> io::Result<Output> {
        self.remaining().map_err(|_| io::ErrorKind::Interrupted)?;
        let mut child = command
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        let error = loop {
            let Ok(remaining) = self.remaining() else {
                break io::ErrorKind::Interrupted.into();
            };
            match child.try_wait() {
                Ok(Some(_)) => return child.wait_with_output(),
                Ok(None) => self.clock.sleep(remaining.min(Duration::from_millis(10))),
                Err(error) => break error,
            }
        };
        let _ = child.kill();
        let _ = child.wait();
        Err(error)
    }
}
