//! Per-project Docker context over SSH: keypair, ssh_config and context lifecycle.
use super::exec::{docker_command, resolve_docker_bin, DockerSession};
use super::transport;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::net::Ipv4Addr;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

pub(super) const DOCKER_USER: &str = "vzctl";

pub(super) fn context_name(project: &str) -> String {
    format!("vzctl-{project}")
}

pub(super) fn ssh_hostname(project: &str) -> String {
    format!("docker.svc.{project}.vz.test")
}

pub(super) fn project_docker_dir(state_dir: &Path, project: &str) -> PathBuf {
    state_dir.join("projects").join(project).join("docker")
}

pub(crate) fn ensure_ssh_keypair(
    state_dir: &Path,
    project: &str,
) -> Result<(PathBuf, String), String> {
    let directory = project_docker_dir(state_dir, project);
    fs::create_dir_all(&directory).map_err(|error| {
        format!(
            "cannot create docker SSH directory {}: {error}",
            directory.display()
        )
    })?;
    fs::set_permissions(&directory, fs::Permissions::from_mode(0o700)).map_err(|error| {
        format!(
            "cannot protect docker SSH directory {}: {error}",
            directory.display()
        )
    })?;

    let private_key = directory.join("id_ed25519");
    let public_key = directory.join("id_ed25519.pub");
    if !private_key.exists() {
        let status = Command::new("ssh-keygen")
            .args([
                "-t",
                "ed25519",
                "-N",
                "",
                "-C",
                &format!("vzctl-docker@{project}"),
                "-f",
            ])
            .arg(&private_key)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .status()
            .map_err(|error| format!("ssh-keygen failed: {error}"))?;
        if !status.success() {
            return Err(format!("ssh-keygen exited with {status}"));
        }
    }
    fs::set_permissions(&private_key, fs::Permissions::from_mode(0o600)).ok();
    let mut pubkey = String::new();
    File::open(&public_key)
        .and_then(|mut file| file.read_to_string(&mut pubkey))
        .map_err(|error| format!("cannot read {}: {error}", public_key.display()))?;
    let pubkey = pubkey.trim().to_string();
    if pubkey.is_empty() {
        return Err(format!("empty public key at {}", public_key.display()));
    }
    Ok((private_key, pubkey))
}

fn write_ssh_config(
    state_dir: &Path,
    project: &str,
    private_key: &Path,
    address: Ipv4Addr,
) -> Result<(), String> {
    let directory = project_docker_dir(state_dir, project);
    let config_path = directory.join("ssh_config");
    let host = ssh_hostname(project);
    // Quote paths: Application Support contains spaces (OpenSSH otherwise errors).
    let body = format!(
        "Host {host}\n  HostName {address}\n  Port 22\n  User {DOCKER_USER}\n  IdentityFile \"{}\"\n  IdentitiesOnly yes\n  StrictHostKeyChecking accept-new\n  UserKnownHostsFile \"{}/known_hosts\"\n",
        private_key.display(),
        directory.display()
    );
    let mut file = File::create(&config_path)
        .map_err(|error| format!("cannot write {}: {error}", config_path.display()))?;
    file.write_all(body.as_bytes())
        .map_err(|error| format!("cannot write {}: {error}", config_path.display()))?;
    fs::set_permissions(&config_path, fs::Permissions::from_mode(0o600)).ok();
    Ok(())
}

pub(super) fn ssh_config_path(state_dir: &Path, project: &str) -> PathBuf {
    project_docker_dir(state_dir, project).join("ssh_config")
}

/// Make `~/.ssh/config` include the project's ssh_config. An `Include` below a
/// `Host` block only applies to that host, so `Match all` ends the block first.
fn ensure_user_ssh_include(ssh_config: &Path) -> Result<(), String> {
    let Some(home) = std::env::var_os("HOME") else {
        return Ok(());
    };
    let ssh_dir = PathBuf::from(home).join(".ssh");
    fs::create_dir_all(&ssh_dir)
        .map_err(|error| format!("cannot create {}: {error}", ssh_dir.display()))?;
    let user_config = ssh_dir.join("config");
    let include = format!("Include \"{}\"", ssh_config.display());
    let existing = fs::read_to_string(&user_config).unwrap_or_default();
    if existing.lines().any(|line| {
        let trimmed = line.trim();
        trimmed == include || trimmed.contains(&ssh_config.display().to_string())
    }) {
        return Ok(());
    }
    let mut file = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&user_config)
        .map_err(|error| format!("cannot update {}: {error}", user_config.display()))?;
    if !existing.is_empty() && !existing.ends_with('\n') {
        file.write_all(b"\n")
            .map_err(|error| format!("cannot update {}: {error}", user_config.display()))?;
    }
    writeln!(file, "\n# vzctl docker context\nMatch all\n{include}")
        .map_err(|error| format!("cannot update {}: {error}", user_config.display()))?;
    let _ = fs::set_permissions(&user_config, fs::Permissions::from_mode(0o600));
    Ok(())
}

pub(crate) fn ensure_context(
    project: &str,
    state_dir: &Path,
    vm_key: Option<&str>,
) -> Result<String, String> {
    // Resolve before writing keys/config or touching Docker contexts. The service
    // alias may legitimately be an HTTP ingress endpoint on host loopback.
    let address = transport::management_address(project, state_dir, vm_key)?;
    let name = context_name(project);
    let (private_key, _) = ensure_ssh_keypair(state_dir, project)?;
    write_ssh_config(state_dir, project, &private_key, address)?;
    let hostname = ssh_hostname(project);
    let docker_host = format!("ssh://{DOCKER_USER}@{hostname}");
    let ssh_config = ssh_config_path(state_dir, project);
    // Recreated VMs rotate SSH host keys; drop stale pins so accept-new can relearn.
    let project_dir = project_docker_dir(state_dir, project);
    let _ = fs::remove_file(project_dir.join("known_hosts"));
    let _ = Command::new("ssh-keygen")
        .args(["-R", &hostname])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    // Docker Desktop often ignores DOCKER_SSH_COMMAND; Include makes IdentityFile visible.
    ensure_user_ssh_include(&ssh_config)?;
    let ssh_command = ssh_command(state_dir, project);

    let docker = resolve_docker_bin()?;
    let existing = Command::new(&docker)
        .args(["context", "ls", "--format", "{{.Name}}"])
        .output();
    match existing {
        Ok(output) if output.status.success() => {
            let names = String::from_utf8_lossy(&output.stdout);
            if names.lines().any(|line| line.trim() == name) {
                let status = Command::new(&docker)
                    .args(["context", "update", &name, "--docker"])
                    .arg(format!("host={docker_host}"))
                    .env("DOCKER_SSH_COMMAND", &ssh_command)
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status()
                    .map_err(|error| format!("docker context update failed: {error}"))?;
                if !status.success() {
                    // Older docker may lack update; recreate.
                    let _ = Command::new(&docker)
                        .args(["context", "rm", "-f", &name])
                        .stdout(Stdio::null())
                        .stderr(Stdio::null())
                        .status();
                } else {
                    return Ok(name);
                }
            }
        }
        Ok(_) | Err(_) => {}
    }

    let status = Command::new(&docker)
        .args(["context", "create", &name, "--docker"])
        .arg(format!("host={docker_host}"))
        .env("DOCKER_SSH_COMMAND", &ssh_command)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map_err(|error| format!("docker context create failed: {error}"))?;
    if !status.success() {
        return Err(format!("docker context create exited with {status}"));
    }
    Ok(name)
}

pub(crate) fn remove_context(project: &str) -> Result<(), String> {
    let name = context_name(project);
    let Ok(docker) = resolve_docker_bin() else {
        return Ok(());
    };
    let status = Command::new(&docker)
        .args(["context", "rm", "-f", &name])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map_err(|error| format!("docker context rm failed: {error}"))?;
    if !status.success() {
        // Missing context is fine on purge.
        return Ok(());
    }
    Ok(())
}

pub(super) fn context_ping(project: &str) -> Result<(), String> {
    let name = context_name(project);
    let output = docker_command()?
        .args(["--context", &name, "info"])
        .output()
        .map_err(|error| format!("docker info failed: {error}"))?;
    if output.status.success() {
        Ok(())
    } else {
        Err(format!(
            "docker context {name} ping failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ))
    }
}

/// Ensure the project context points at `vm_key` and return a session on it.
pub(super) fn docker_session(
    project: &str,
    state_dir: &Path,
    vm_key: &str,
) -> Result<DockerSession, String> {
    Ok(DockerSession {
        context: ensure_context(project, state_dir, Some(vm_key))?,
        ssh_command: ssh_command(state_dir, project),
    })
}

/// `DOCKER_SSH_COMMAND` for the project's context: its ssh_config and key, host keys
/// learned on first contact.
pub(super) fn ssh_command(state_dir: &Path, project: &str) -> String {
    let private_key = project_docker_dir(state_dir, project).join("id_ed25519");
    let ssh_config = ssh_config_path(state_dir, project);
    format!(
        "ssh -F \"{}\" -i \"{}\" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new",
        ssh_config.display(),
        private_key.display()
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn context_and_host_names() {
        assert_eq!(context_name("edge-dmz"), "vzctl-edge-dmz");
        assert_eq!(ssh_hostname("edge-dmz"), "docker.svc.edge-dmz.vz.test");
    }

    #[test]
    fn docker_ssh_transport_does_not_resolve_the_ingress_service_alias() {
        let root = std::env::temp_dir().join(format!("vzctl-ssh-ingress-{}", std::process::id()));
        let directory = project_docker_dir(&root, "controller-lab");
        fs::create_dir_all(&directory).unwrap();
        let key = directory.join("id_ed25519");
        fs::write(&key, "synthetic-unused-key").unwrap();
        write_ssh_config(
            &root,
            "controller-lab",
            &key,
            "10.123.0.10".parse().unwrap(),
        )
        .unwrap();
        let output = Command::new("ssh")
            .args(["-G", "-F"])
            .arg(ssh_config_path(&root, "controller-lab"))
            .arg(ssh_hostname("controller-lab"))
            .output()
            .unwrap();
        assert!(output.status.success());
        let effective = String::from_utf8(output.stdout).unwrap();
        // The app is legitimately published at docker.svc.* -> 127.0.0.1.
        // SSH must instead reach the selected VM directly, without DNS lookup.
        assert!(
            effective.lines().any(|line| line == "hostname 10.123.0.10"),
            "SSH still resolves the app's service alias"
        );
        assert!(effective.lines().any(|line| line == "user vzctl"));
        assert!(effective.lines().any(|line| line == "port 22"));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn user_ssh_include_applies_after_an_existing_host_block() {
        let _env = crate::test_env::lock();
        let home = tempfile::tempdir().unwrap();
        let user_config = home.path().join(".ssh/config");
        fs::create_dir_all(user_config.parent().unwrap()).unwrap();
        fs::write(&user_config, "Host github.com\n  User git\n").unwrap();
        let project_config = home.path().join("ssh_config");
        fs::write(
            &project_config,
            "Host docker.svc.demo.vz.test\n  HostName 10.123.0.10\n",
        )
        .unwrap();
        let previous = std::env::var_os("HOME");
        std::env::set_var("HOME", home.path());
        let result = ensure_user_ssh_include(&project_config)
            .and_then(|()| ensure_user_ssh_include(&project_config));
        match previous {
            Some(path) => std::env::set_var("HOME", path),
            None => std::env::remove_var("HOME"),
        }
        result.unwrap();

        let output = Command::new("ssh")
            .args(["-G", "-F"])
            .arg(&user_config)
            .arg("docker.svc.demo.vz.test")
            .output()
            .unwrap();
        let effective = String::from_utf8(output.stdout).unwrap();
        assert!(effective.lines().any(|line| line == "hostname 10.123.0.10"));
        let body = fs::read_to_string(&user_config).unwrap();
        assert_eq!(body.matches("Include ").count(), 1);
    }

    #[test]
    fn write_ssh_config_quotes_paths_with_spaces() {
        let root = std::env::temp_dir().join(format!("vzctl-ssh-config-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let docker_dir = root.join("projects/edge-dmz/docker");
        fs::create_dir_all(&docker_dir).unwrap();
        let key = docker_dir.join("id_ed25519");
        fs::write(&key, "dummy").unwrap();
        write_ssh_config(&root, "edge-dmz", &key, "10.95.0.10".parse().unwrap()).unwrap();
        let body = fs::read_to_string(ssh_config_path(&root, "edge-dmz")).unwrap();
        assert!(
            body.contains(&format!("IdentityFile \"{}\"", key.display())),
            "expected quoted IdentityFile, got:\n{body}"
        );
        assert!(
            body.contains(&format!(
                "UserKnownHostsFile \"{}/known_hosts\"",
                docker_dir.display()
            )),
            "expected quoted UserKnownHostsFile, got:\n{body}"
        );
        let _ = fs::remove_dir_all(&root);
    }
}
