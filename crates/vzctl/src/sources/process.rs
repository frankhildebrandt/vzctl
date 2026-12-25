//! Child processes under a deadline. The caller decides which streams are
//! piped (captured) and which pass through to the job log.
use std::io::Read;
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const POLL: Duration = Duration::from_millis(20);

pub(super) struct Finished {
    pub(super) success: bool,
    pub(super) code: Option<i32>,
    /// Captured stdout; empty when stdout was not piped.
    pub(super) stdout: Vec<u8>,
    /// Captured stderr; empty when stderr was not piped.
    pub(super) stderr: Vec<u8>,
}

/// Spawns `command` with stdin closed and waits up to `timeout`, killing it
/// afterwards. Streams the caller set to `Stdio::piped()` are captured. After a
/// timeout nobody waits for the pipes: a grandchild (ssh below git) may hold them.
pub(super) fn run(command: &mut Command, timeout: Duration) -> Result<Finished, String> {
    let program = command.get_program().to_string_lossy().into_owned();
    let mut child = command
        .stdin(Stdio::null())
        .spawn()
        .map_err(|error| format!("cannot run {program}: {error}"))?;
    let stdout = drain(child.stdout.take());
    let stderr = drain(child.stderr.take());
    let status = wait(&mut child, timeout, &program)?;
    Ok(Finished {
        success: status.success(),
        code: status.code(),
        stdout: stdout.join().unwrap_or_default(),
        stderr: stderr.join().unwrap_or_default(),
    })
}

fn drain(pipe: Option<impl Read + Send + 'static>) -> thread::JoinHandle<Vec<u8>> {
    thread::spawn(move || {
        let mut text = Vec::new();
        if let Some(mut pipe) = pipe {
            let _ = pipe.read_to_end(&mut text);
        }
        text
    })
}

fn wait(
    child: &mut Child,
    timeout: Duration,
    program: &str,
) -> Result<std::process::ExitStatus, String> {
    let deadline = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return Ok(status),
            Ok(None) if Instant::now() >= deadline => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("{program} timed out after {}s", timeout.as_secs()));
            }
            Ok(None) => thread::sleep(POLL),
            Err(error) => return Err(format!("cannot wait for {program}: {error}")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timeout_does_not_wait_for_a_grandchild_holding_the_pipes() {
        let started = Instant::now();
        let result = run(
            Command::new("sh")
                .args(["-c", "sleep 5 & wait"])
                .stdout(Stdio::piped())
                .stderr(Stdio::piped()),
            Duration::from_millis(200),
        );
        assert!(result.is_err_and(|error| error.contains("timed out")));
        assert!(started.elapsed() < Duration::from_secs(3));
    }
}
