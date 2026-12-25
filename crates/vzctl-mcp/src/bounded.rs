//! Bounded `vzctl` subprocess execution for long-running or generic CLI calls.

use crate::util::json_pretty;
use crate::VzctlCli;
use serde_json::{json, Value};
use std::io::Read;
use std::os::unix::process::CommandExt;
use std::process::{Child, Command, Stdio};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

/// Maximum captured stdout bytes; the remainder is drained and dropped.
const STDOUT_LIMIT: usize = 256 * 1024;
/// Maximum captured stderr bytes.
const STDERR_LIMIT: usize = 16 * 1024;

/// Captured result of a bounded CLI run.
#[derive(Debug)]
pub(crate) struct RunOutput {
    pub exit_code: Option<i32>,
    pub stdout: String,
    pub stderr: String,
    pub truncated: bool,
    pub timed_out: bool,
}

impl RunOutput {
    /// True when the process exited with status 0 inside the deadline.
    pub fn success(&self) -> bool {
        self.exit_code == Some(0) && !self.timed_out
    }

    /// JSON view for agents; stdout is embedded as JSON when it parses.
    pub fn to_json(&self) -> Value {
        let stdout = serde_json::from_str::<Value>(self.stdout.trim())
            .unwrap_or_else(|_| Value::String(self.stdout.clone()));
        json!({
            "exit_code": self.exit_code,
            "timed_out": self.timed_out,
            "truncated": self.truncated,
            "stdout": stdout,
            "stderr": self.stderr,
        })
    }
}

impl VzctlCli {
    /// Runs `vzctl` without stdin, capping output and killing it after `timeout`.
    ///
    /// The child leads its own process group so that the deadline also ends its
    /// descendants, which would otherwise keep the output pipes open.
    pub(crate) fn run_bounded(
        &self,
        args: &[String],
        timeout: Duration,
    ) -> Result<RunOutput, String> {
        let mut child = Command::new(self.binary())
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .process_group(0)
            .spawn()
            .map_err(|error| format!("failed to spawn {}: {error}", self.binary().display()))?;
        let stdout = capture(child.stdout.take(), STDOUT_LIMIT);
        let stderr = capture(child.stderr.take(), STDERR_LIMIT);
        let (exit_code, timed_out) = wait_until(&mut child, Instant::now() + timeout)?;
        let (stdout, stdout_cut) = join(stdout);
        let (stderr, stderr_cut) = join(stderr);
        Ok(RunOutput {
            exit_code,
            stdout,
            stderr,
            truncated: stdout_cut || stderr_cut,
            timed_out,
        })
    }

    /// Runs a JSON-envelope command; failures return the envelope as the error text.
    pub(crate) fn run_envelope(
        &self,
        args: &[String],
        timeout: Duration,
    ) -> Result<String, String> {
        let output = self.run_bounded(args, timeout)?;
        let rendered = match serde_json::from_str::<Value>(output.stdout.trim()) {
            Ok(envelope) => json_pretty(&envelope),
            Err(_) => json_pretty(&output.to_json()),
        };
        if output.success() {
            Ok(rendered)
        } else {
            Err(rendered)
        }
    }
}

type Capture = JoinHandle<(String, bool)>;

fn capture(pipe: Option<impl Read + Send + 'static>, limit: usize) -> Option<Capture> {
    pipe.map(|mut pipe| {
        thread::spawn(move || {
            let mut kept = Vec::new();
            let mut buffer = [0u8; 8192];
            let mut truncated = false;
            while let Ok(size) = pipe.read(&mut buffer) {
                if size == 0 {
                    break;
                }
                let room = limit.saturating_sub(kept.len());
                kept.extend_from_slice(&buffer[..size.min(room)]);
                truncated |= size > room;
            }
            (String::from_utf8_lossy(&kept).into_owned(), truncated)
        })
    })
}

fn join(handle: Option<Capture>) -> (String, bool) {
    handle
        .and_then(|handle| handle.join().ok())
        .unwrap_or_default()
}

/// Kills the process group led by `child`, which must not have been reaped yet.
fn kill_group(child: &Child) {
    // SAFETY: plain signal syscall; the unreaped child still owns its group id.
    unsafe { libc::kill(-(child.id() as i32), libc::SIGKILL) };
}

fn wait_until(child: &mut Child, deadline: Instant) -> Result<(Option<i32>, bool), String> {
    loop {
        if let Some(status) = child.try_wait().map_err(|error| error.to_string())? {
            return Ok((status.code(), false));
        }
        if Instant::now() >= deadline {
            kill_group(child);
            let _ = child.wait();
            return Ok((None, true));
        }
        thread::sleep(Duration::from_millis(50));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn fake_cli(name: &str, script: &str) -> VzctlCli {
        let path =
            std::env::temp_dir().join(format!("vzctl-mcp-bounded-{name}-{}", std::process::id()));
        std::fs::write(&path, format!("#!/bin/sh\n{script}\n")).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        VzctlCli::for_test(path)
    }

    #[test]
    fn captures_exit_code_and_json_stdout() {
        let cli = fake_cli("ok", r#"echo '{"status":"ok"}'; echo diag >&2; exit 3"#);
        let output = cli.run_bounded(&[], Duration::from_secs(5)).unwrap();
        assert_eq!(output.exit_code, Some(3));
        assert_eq!(output.to_json()["stdout"]["status"], "ok");
        assert_eq!(output.stderr.trim(), "diag");
    }

    #[test]
    fn kills_hanging_process_tree_at_deadline() {
        let cli = fake_cli("hang", "sleep 8; true");
        let started = Instant::now();
        let output = cli.run_bounded(&[], Duration::from_millis(200)).unwrap();
        assert!(started.elapsed() < Duration::from_secs(4));
        assert!(output.timed_out);
        assert!(!output.success());
    }

    #[test]
    fn caps_large_output() {
        let cli = fake_cli("big", "head -c 600000 /dev/zero | tr '\\0' a");
        let output = cli.run_bounded(&[], Duration::from_secs(5)).unwrap();
        assert!(output.truncated);
        assert_eq!(output.stdout.len(), STDOUT_LIMIT);
    }
}
