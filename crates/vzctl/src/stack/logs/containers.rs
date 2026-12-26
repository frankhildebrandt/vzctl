//! Docker reads use the normal no-start transport, pinned to a single VM.
//! Run them serially: the SSH context is shared by the project's Docker VMs.
use super::{Message, Report, Source, MAX_BYTES, TIMEOUT};
use crate::config::VmConfig;
use crate::docker::log_args;
use std::collections::{BTreeMap, BTreeSet};
use std::io::Read;
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

// Ask Docker for exact label values. The comma-separated .Labels field is
// ambiguous and full inspect output would include the container environment.
const ROW: &str = r#"[{{json .ID}},{{json .Names}},{{json (.Label "vzctl.dev/managed")}},{{json (.Label "vzctl.dev/vm")}},{{json (.Label "com.docker.compose.project")}}]"#;

pub(super) fn collect(project: &str, key: &str, vm: &VmConfig, report: &mut Report) {
    let vm_id = crate::vm_create::runtime_vm_id(project, key);
    let listing = docker(project, key, ["ps", "--all", "--no-trunc", "--format", ROW]);
    let (stdout, _) = match listing {
        Ok(result) => result,
        Err(error) => return report.fail(Source::new(&vm_id, "docker"), error),
    };
    let projects: BTreeSet<_> = vm
        .compose_files
        .iter()
        .map(|file| file.project_name(key))
        .collect();
    let mut containers = BTreeMap::new();
    let mut invalid = false;
    for row in stdout.lines() {
        let Ok([id, name, managed, owner, compose]) = serde_json::from_str::<[String; 5]>(row)
        else {
            invalid = true;
            continue;
        };
        let declared = managed == "true" && owner == key && vm.containers.contains_key(&name);
        let composed = owner.is_empty() && projects.contains(&compose);
        if !declared && !composed {
            continue;
        }
        if id.is_empty()
            || !id.bytes().all(|b| b.is_ascii_hexdigit())
            || name.is_empty()
            || name.len() > 255
            || !name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        {
            invalid = true;
            continue;
        }
        containers.insert(name, id);
    }
    if invalid {
        report.fail(Source::new(&vm_id, "docker"), "invalid container inventory");
    }
    for name in vm.containers.keys() {
        if !containers.contains_key(name) {
            report.fail(
                Source::container(&vm_id, name),
                "managed container not found",
            );
        }
    }
    for (name, id) in containers {
        let source = Source::container(&vm_id, &name);
        // Read by the discovered ID. A name could have been reused in between.
        match docker(project, key, log_args(&id, report.tail as u32)) {
            Ok((stdout, stderr)) => {
                // Preserve both streams until after credential filtering and
                // clock checks. Sorting raw strings can split undated PEMs.
                let streams = [&stdout, &stderr].map(|stream| {
                    let mut lines: Vec<_> = stream
                        .lines()
                        .rev()
                        .take(report.tail + 1)
                        .map(Message::parse)
                        .collect();
                    lines.reverse();
                    lines
                });
                report.add_streams(source, streams, false);
            }
            Err(error) => report.fail(source, error),
        }
    }
}

fn docker<S: AsRef<std::ffi::OsStr>>(
    project: &str,
    key: &str,
    args: impl IntoIterator<Item = S>,
) -> Result<(String, String), String> {
    let executable = std::env::current_exe().map_err(|e| e.to_string())?;
    let mut command = Command::new(executable);
    command
        .args([
            "docker",
            "--project",
            project,
            "--no-start",
            "--vm",
            key,
            "--",
        ])
        .args(args);
    run(&mut command, TIMEOUT)
}

fn capture(pipe: impl Read + Send + 'static) -> thread::JoinHandle<Result<String, String>> {
    thread::spawn(move || {
        let mut bytes = Vec::new();
        pipe.take(MAX_BYTES as u64 + 1)
            .read_to_end(&mut bytes)
            .map_err(|e| e.to_string())?;
        if bytes.len() > MAX_BYTES {
            return Err("Docker response too large".into());
        }
        Ok(String::from_utf8_lossy(&bytes).into_owned())
    })
}

fn run(command: &mut Command, timeout: Duration) -> Result<(String, String), String> {
    let deadline = Instant::now() + timeout;
    let mut child = command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .process_group(0)
        .spawn()
        .map_err(|e| e.to_string())?;
    let stdout = capture(child.stdout.take().expect("piped stdout"));
    let stderr = capture(child.stderr.take().expect("piped stderr"));
    // Reap only once both pipes are closed, so a hanging ssh grandchild is
    // still covered by the same deadline and the group ID cannot be reused.
    let error = loop {
        if stdout.is_finished() && stderr.is_finished() {
            match child.try_wait() {
                Ok(Some(status)) => {
                    let stdout = stdout.join().map_err(|_| "Docker stdout failed")??;
                    let stderr = stderr.join().map_err(|_| "Docker stderr failed")??;
                    if !status.success() {
                        return Err(format!("Docker failed ({status})"));
                    }
                    return Ok((stdout, stderr));
                }
                Ok(None) => {}
                Err(error) => break error.to_string(),
            }
        }
        if Instant::now() >= deadline {
            break "timeout".into();
        }
        thread::sleep(Duration::from_millis(10));
    };
    // SAFETY: this unreaped child leads a new process group owned by us.
    unsafe { libc::kill(-(child.id() as i32), libc::SIGKILL) };
    let _ = child.wait();
    Err(error)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deadline_covers_inherited_pipes_and_both_streams_have_a_limit() {
        let start = Instant::now();
        let result = run(
            Command::new("/bin/sh").args(["-c", "/bin/sleep 30 & exit 0"]),
            Duration::from_millis(150),
        );
        assert_eq!(result.unwrap_err(), "timeout");
        assert!(start.elapsed() < Duration::from_secs(3));
        for redirect in ["", " >&2"] {
            let script = format!("/usr/bin/head -c {} /dev/zero{redirect}", MAX_BYTES + 1);
            let result = run(Command::new("/bin/sh").args(["-c", &script]), TIMEOUT);
            assert_eq!(result.unwrap_err(), "Docker response too large");
        }
    }
}
