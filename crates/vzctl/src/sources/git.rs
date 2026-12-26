//! Runs the host `git` binary non-interactively under a deadline. A fetch must
//! never hang on a credential or host-key prompt inside a LaunchAgent.
use super::process;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::Duration;

/// Network operations (fetch, clone).
pub(super) const NETWORK_TIMEOUT: Duration = Duration::from_secs(120);
/// Local Git operations.
pub(super) const LOCAL_TIMEOUT: Duration = Duration::from_secs(20);

/// Runs `git -C dir args…` and returns trimmed stdout, or stderr as error.
pub(super) fn git(dir: &Path, args: &[&str], timeout: Duration) -> Result<String, String> {
    text(git_raw(dir, args, timeout)?)
}

/// Returns the original bytes for machine-readable Git output containing paths.
pub(super) fn git_raw(dir: &Path, args: &[&str], timeout: Duration) -> Result<Vec<u8>, String> {
    let mut command = Command::new("git");
    command.arg("-C").arg(dir).args(args);
    run(command, timeout)
}

/// Runs `git args…` without a working directory (e.g. `clone`).
pub(super) fn git_global(args: &[&str], timeout: Duration) -> Result<String, String> {
    let mut command = Command::new("git");
    command.args(args);
    text(run(command, timeout)?)
}

pub(super) fn text(stdout: Vec<u8>) -> Result<String, String> {
    String::from_utf8(stdout)
        .map(|text| text.trim_end().to_string())
        .map_err(|_| "git returned non-UTF-8 text".into())
}

pub(super) fn run(mut command: Command, timeout: Duration) -> Result<Vec<u8>, String> {
    non_interactive(&mut command);
    command.stdout(Stdio::piped()).stderr(Stdio::piped());
    let finished = process::run(&mut command, timeout)?;
    if finished.success {
        Ok(finished.stdout)
    } else {
        Err(first_error_line(&String::from_utf8_lossy(&finished.stderr)))
    }
}

/// Disables every prompt: terminal credentials, askpass, Git Credential
/// Manager dialogs and SSH host keys/passwords. Keychain/agent auth still works.
fn non_interactive(command: &mut Command) {
    command
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GCM_INTERACTIVE", "never")
        .env("GIT_ASKPASS", "/usr/bin/false")
        .env("SSH_ASKPASS", "/usr/bin/false")
        .env("LC_ALL", "C");
    if std::env::var_os("GIT_SSH_COMMAND").is_none() {
        command.env("GIT_SSH_COMMAND", "ssh -o BatchMode=yes");
    }
}

/// Git prints hints after the actual error; the first `fatal:`/`error:` line matters.
fn first_error_line(stderr: &str) -> String {
    let lines = stderr
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty());
    lines
        .clone()
        .find(|line| line.starts_with("fatal:") || line.starts_with("error:"))
        .or_else(|| lines.clone().next())
        .unwrap_or("git failed")
        .to_string()
}
