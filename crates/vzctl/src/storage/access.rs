//! Whether the files at a location can be used right now.
use std::fs;
use std::io::{self, ErrorKind};
use std::path::Path;
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

/// Long enough for a sleeping hard disk to spin up.
const ANSWER_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Access {
    Available,
    /// The volume is not connected.
    Missing,
    /// Connected, but macOS privacy settings refuse access.
    Denied,
    /// Connected, but it does not answer: macOS asks the user for permission
    /// and holds every access back until then.
    Waiting,
}

impl Access {
    /// Opens `directory`, which is what makes macOS ask for permission.
    pub(super) fn to(directory: &Path) -> Self {
        let directory = directory.to_path_buf();
        Self::from_answer(ANSWER_TIMEOUT, move || fs::read_dir(directory).map(drop))
    }

    /// Runs `open` on a thread of its own: nothing can interrupt it while
    /// macOS waits for the user.
    pub(super) fn from_answer(
        timeout: Duration,
        open: impl FnOnce() -> io::Result<()> + Send + 'static,
    ) -> Self {
        let (sender, answer) = mpsc::channel();
        thread::spawn(move || sender.send(open()));
        match answer.recv_timeout(timeout) {
            Ok(Ok(())) => Self::Available,
            Ok(Err(error)) if error.kind() == ErrorKind::PermissionDenied => Self::Denied,
            Ok(Err(_)) => Self::Missing,
            Err(_) => Self::Waiting,
        }
    }

    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Available => "available",
            Self::Missing => "missing",
            Self::Denied => "denied",
            Self::Waiting => "waiting",
        }
    }

    /// Says what to do when `name` is unusable; `purpose` completes "… to".
    pub(super) fn problem(self, name: &str, purpose: &str) -> Option<String> {
        match self {
            Self::Available => None,
            Self::Missing => Some(format!(
                "{name} is not connected; connect it to {purpose}"
            )),
            Self::Denied => Some(format!(
                "macOS denies access to {name}; allow it in System Settings > Privacy & Security > Files and Folders to {purpose}"
            )),
            Self::Waiting => Some(format!(
                "{name} does not answer; allow access in the macOS dialog, then try again to {purpose}"
            )),
        }
    }
}
