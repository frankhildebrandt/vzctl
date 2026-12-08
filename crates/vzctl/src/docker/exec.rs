//! Locating and invoking the host `docker` CLI.
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

/// Resolve the host `docker` CLI. LaunchAgent-spawned apply jobs often inherit a
/// minimal PATH without Homebrew (`/opt/homebrew/bin`).
pub(super) fn resolve_docker_bin() -> Result<PathBuf, String> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Some(path) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path) {
            candidates.push(dir.join("docker"));
        }
    }
    candidates.extend([
        PathBuf::from("/opt/homebrew/bin/docker"),
        PathBuf::from("/usr/local/bin/docker"),
    ]);
    for candidate in candidates {
        if candidate.is_file() {
            return Ok(candidate);
        }
    }
    Err("docker CLI not found (install Docker or ensure /opt/homebrew/bin is on PATH)".into())
}

pub(super) fn docker_command() -> Result<Command, String> {
    Ok(Command::new(resolve_docker_bin()?))
}

pub(super) fn docker_binary_available() -> bool {
    let Ok(docker) = resolve_docker_bin() else {
        return false;
    };
    docker_cli_available_at(&docker)
}

fn docker_cli_available_at(docker: &Path) -> bool {
    // Client availability must not depend on the selected default daemon.
    // Managed VM contexts are checked separately by doctor_check.
    Command::new(docker)
        .arg("--version")
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

pub(super) fn docker_output(
    context: &str,
    ssh_command: &str,
    args: &[String],
) -> Result<(u8, String, String), String> {
    let output = docker_command()?
        .arg("--context")
        .arg(context)
        .args(args)
        .env("DOCKER_SSH_COMMAND", ssh_command)
        .output()
        .map_err(|error| format!("docker failed: {error}"))?;
    let code = output.status.code().unwrap_or(1) as u8;
    let stdout = String::from_utf8_lossy(&output.stdout).to_string();
    let stderr = String::from_utf8_lossy(&output.stderr).to_string();
    Ok((code, stdout, stderr))
}

/// A Docker context plus the SSH command that reaches its engine.
pub(super) struct DockerSession {
    pub(super) context: String,
    pub(super) ssh_command: String,
}

impl DockerSession {
    /// Run `docker --context … <args>`; returns exit code, stdout and stderr.
    pub(super) fn output(&self, args: &[String]) -> Result<(u8, String, String), String> {
        docker_output(&self.context, &self.ssh_command, args)
    }

    /// Run `docker --context … <args>` and fail with `{what} failed: <stderr>`
    /// on a non-zero exit; returns stdout.
    pub(super) fn run(&self, what: &str, args: &[String]) -> Result<String, String> {
        let (code, stdout, stderr) = self.output(args)?;
        if code != 0 {
            return Err(format!("{what} failed: {}", stderr.trim()));
        }
        Ok(stdout)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn docker_cli_probe_does_not_require_a_default_daemon() {
        let root = std::env::temp_dir().join(format!(
            "vzctl-docker-probe-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir(&root).unwrap();
        let binary = root.join("docker");
        fs::write(
            &binary,
            "#!/bin/sh\nif [ \"$#\" = 1 ] && [ \"$1\" = --version ]; then\n  echo 'Docker version test'\n  exit 0\nfi\n# Installed client, unreachable default engine.\nexit 1\n",
        )
        .unwrap();
        fs::set_permissions(&binary, fs::Permissions::from_mode(0o700)).unwrap();
        let available = docker_cli_available_at(&binary);
        fs::remove_dir_all(root).unwrap();
        assert!(
            available,
            "installed client must not require a default engine"
        );
    }

    #[test]
    fn resolve_docker_bin_reports_missing_clearly_or_finds_binary() {
        match resolve_docker_bin() {
            Ok(path) => assert!(
                path.file_name().and_then(|n| n.to_str()) == Some("docker"),
                "unexpected docker path {}",
                path.display()
            ),
            Err(message) => assert!(
                message.contains("docker CLI not found"),
                "unexpected error: {message}"
            ),
        }
    }
}
