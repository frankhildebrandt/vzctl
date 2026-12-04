mod bindings;

use crate::config::ContainerConfig;
pub(crate) use bindings::for_vm as binding_consumers;
use serde_json::{json, Value as JsonValue};
use serde_yaml::Value as YamlValue;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::{Read, Write};
use std::net::Ipv4Addr;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

mod cli;
mod transport;

pub(crate) use cli::command;

const API_VERSION: &str = "vzctl.dev/v1";
const DOCKER_USER: &str = "vzctl";

/// Resolve the host `docker` CLI. LaunchAgent-spawned apply jobs often inherit a
/// minimal PATH without Homebrew (`/opt/homebrew/bin`).
fn resolve_docker_bin() -> Result<PathBuf, String> {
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

fn docker_command() -> Result<Command, String> {
    Ok(Command::new(resolve_docker_bin()?))
}

pub(crate) fn context_name(project: &str) -> String {
    format!("vzctl-{project}")
}

pub(crate) fn ssh_hostname(project: &str) -> String {
    format!("docker.svc.{project}.vz.test")
}

pub(crate) fn project_docker_dir(state_dir: &Path, project: &str) -> PathBuf {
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

pub(crate) fn ssh_config_path(state_dir: &Path, project: &str) -> PathBuf {
    project_docker_dir(state_dir, project).join("ssh_config")
}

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
    writeln!(file, "\n# vzctl docker context\n{include}")
        .map_err(|error| format!("cannot update {}: {error}", user_config.display()))?;
    let _ = fs::set_permissions(&user_config, fs::Permissions::from_mode(0o600));
    Ok(())
}

pub(crate) fn docker_role_cloud_config(
    pubkey: &str,
    include_engine: bool,
    docker_bip: Option<&str>,
) -> YamlValue {
    let mut map = serde_yaml::Mapping::new();
    let mut users = Vec::new();
    let mut user = serde_yaml::Mapping::new();
    user.insert(
        YamlValue::String("name".into()),
        YamlValue::String(DOCKER_USER.into()),
    );
    user.insert(
        YamlValue::String("groups".into()),
        YamlValue::Sequence(vec![
            YamlValue::String("sudo".into()),
            YamlValue::String("docker".into()),
        ]),
    );
    user.insert(
        YamlValue::String("shell".into()),
        YamlValue::String("/bin/bash".into()),
    );
    user.insert(
        YamlValue::String("sudo".into()),
        YamlValue::String("ALL=(ALL) NOPASSWD:ALL".into()),
    );
    user.insert(
        YamlValue::String("ssh_authorized_keys".into()),
        YamlValue::Sequence(vec![YamlValue::String(pubkey.into())]),
    );
    users.push(YamlValue::Mapping(user));
    map.insert(
        YamlValue::String("users".into()),
        YamlValue::Sequence(users),
    );

    // `vm exec` runs as vzctl-agent; docker.sock is root:docker mode 660.
    // Restart the agent so the long-lived process picks up supplementary groups.
    let agent_docker_group = YamlValue::Sequence(vec![
        YamlValue::String("sh".into()),
        YamlValue::String("-c".into()),
        YamlValue::String(
            "getent group docker >/dev/null && usermod -aG docker vzctl-agent \
             && (systemctl try-restart vzctl-agent || true) || true"
                .into(),
        ),
    ]);

    if include_engine {
        map.insert(
            YamlValue::String("package_update".into()),
            YamlValue::Bool(true),
        );
        map.insert(
            YamlValue::String("packages".into()),
            YamlValue::Sequence(vec![YamlValue::String("docker.io".into())]),
        );
        let bootcmd = vec![YamlValue::String(
            r#"(
  set -e
  if ! findmnt /var/lib/docker >/dev/null 2>&1; then
    ROOT_DISK=$(findmnt -n -o SOURCE / | sed 's/[0-9]*$//;s#^/dev/##')
    DEV=$(lsblk -ndo NAME,TYPE,RO,SIZE | awk -v root="$ROOT_DISK" '
      $2=="disk" && $3==0 && $1!=root { print $1, $4 }' | sort -k2 -h | tail -n1 | awk '{print $1}')
    if [ -n "$DEV" ] && [ -b "/dev/$DEV" ] && [ ! -b "/dev/${DEV}1" ]; then
      parted -s "/dev/$DEV" mklabel gpt mkpart primary ext4 1MiB 100%
      mkfs.ext4 -F "/dev/${DEV}1"
    fi
    if [ -n "$DEV" ] && [ -b "/dev/${DEV}1" ]; then
      mkdir -p /var/lib/docker
      grep -q ' /var/lib/docker ' /etc/fstab || \
        echo "/dev/${DEV}1 /var/lib/docker ext4 defaults,nofail 0 2" >> /etc/fstab
      mount /var/lib/docker || true
    fi
  fi
  mkdir -p /var/lib/docker/apt-cache /var/lib/docker/apt-lists
  printf 'Dir::Cache::Archives "/var/lib/docker/apt-cache";\n' > /etc/apt/apt.conf.d/00vzctl-cache
  printf 'Dir::State::Lists "/var/lib/docker/apt-lists";\n' > /etc/apt/apt.conf.d/00vzctl-lists
) || true
"#
            .into(),
        )];
        let mut runcmd = vec![
            YamlValue::Sequence(vec![
                YamlValue::String("systemctl".into()),
                YamlValue::String("enable".into()),
                YamlValue::String("--now".into()),
                YamlValue::String("docker".into()),
            ]),
            agent_docker_group.clone(),
        ];
        if docker_bip.is_some() {
            // daemon.json is written via write_files; restart after first boot packages.
            runcmd.push(YamlValue::Sequence(vec![
                YamlValue::String("systemctl".into()),
                YamlValue::String("restart".into()),
                YamlValue::String("docker".into()),
            ]));
        }
        map.insert(
            YamlValue::String("bootcmd".into()),
            YamlValue::Sequence(bootcmd),
        );
        map.insert(
            YamlValue::String("runcmd".into()),
            YamlValue::Sequence(runcmd),
        );
    } else {
        map.insert(
            YamlValue::String("runcmd".into()),
            YamlValue::Sequence(vec![agent_docker_group]),
        );
    }

    if let Some(bip) = docker_bip {
        map.insert(
            YamlValue::String("write_files".into()),
            YamlValue::Sequence(vec![docker_daemon_json_write_file(bip)]),
        );
    }

    YamlValue::Mapping(map)
}

fn docker_daemon_json_write_file(bip: &str) -> YamlValue {
    let content = format!("{{\n  \"bip\": \"{bip}\",\n  \"iptables\": false\n}}\n");
    let mut file = serde_yaml::Mapping::new();
    file.insert(
        YamlValue::String("path".into()),
        YamlValue::String("/etc/docker/daemon.json".into()),
    );
    file.insert(
        YamlValue::String("owner".into()),
        YamlValue::String("root:root".into()),
    );
    file.insert(
        YamlValue::String("permissions".into()),
        YamlValue::String("0644".into()),
    );
    file.insert(
        YamlValue::String("content".into()),
        YamlValue::String(content),
    );
    YamlValue::Mapping(file)
}

/// Ensure `/etc/docker/daemon.json` carries the hypernetwork docker bip.
pub(crate) fn ensure_docker_daemon_bip(mut config: YamlValue, bip: &str) -> YamlValue {
    let YamlValue::Mapping(ref mut map) = config else {
        return config;
    };
    let key = YamlValue::String("write_files".into());
    let mut files = match map.remove(&key) {
        Some(YamlValue::Sequence(items)) => items,
        _ => Vec::new(),
    };
    let path = "/etc/docker/daemon.json";
    files.retain(|item| {
        item.as_mapping()
            .and_then(|mapping| mapping.get(YamlValue::String("path".into())))
            .and_then(YamlValue::as_str)
            != Some(path)
    });
    files.push(docker_daemon_json_write_file(bip));
    map.insert(key, YamlValue::Sequence(files));
    config
}

/// Deep-merge cloud-config YAML. System scalars win; sequences are concatenated
/// (system first); mappings are recursively merged.
pub(crate) fn merge_cloud_config(system: YamlValue, user: Option<YamlValue>) -> YamlValue {
    let Some(user) = user else {
        return system;
    };
    merge_yaml(system, user)
}

fn merge_yaml(system: YamlValue, user: YamlValue) -> YamlValue {
    match (system, user) {
        (YamlValue::Mapping(mut system_map), YamlValue::Mapping(user_map)) => {
            for (key, user_value) in user_map {
                match system_map.remove(&key) {
                    Some(system_value) => {
                        system_map.insert(key, merge_yaml(system_value, user_value));
                    }
                    None => {
                        system_map.insert(key, user_value);
                    }
                }
            }
            YamlValue::Mapping(system_map)
        }
        (YamlValue::Sequence(mut system_seq), YamlValue::Sequence(user_seq)) => {
            system_seq.extend(user_seq);
            YamlValue::Sequence(system_seq)
        }
        (system_value, _) => system_value,
    }
}

pub(crate) fn load_user_cloud_init(path: &Path) -> Result<YamlValue, String> {
    let source = fs::read_to_string(path)
        .map_err(|error| format!("cannot read cloud-init {}: {error}", path.display()))?;
    let trimmed = source
        .strip_prefix("#cloud-config")
        .unwrap_or(&source)
        .trim_start_matches(['\n', '\r']);
    serde_yaml::from_str(trimmed)
        .map_err(|error| format!("invalid cloud-init YAML {}: {error}", path.display()))
}

pub(crate) fn render_user_data(config: &YamlValue) -> Result<String, String> {
    let body =
        serde_yaml::to_string(config).map_err(|error| format!("cloud-init render: {error}"))?;
    let body = body.strip_prefix("---\n").unwrap_or(&body).to_string();
    Ok(format!("#cloud-config\n{body}"))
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
    let ssh_command = format!(
        "ssh -F \"{}\" -i \"{}\" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new",
        ssh_config.display(),
        private_key.display()
    );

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
    let _ = private_key;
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

pub(crate) fn context_ping(project: &str) -> Result<(), String> {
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

pub(crate) fn docker_binary_available() -> bool {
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

const LABEL_MANAGED: &str = "vzctl.dev/managed";
const LABEL_VM: &str = "vzctl.dev/vm";
const LABEL_HASH: &str = "vzctl.dev/hash";

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct ContainerDNSAddress {
    pub(crate) name: String,
    pub(crate) ip: Ipv4Addr,
}

/// Ensure compose files + declarative containers for one docker-role VM (ensure-only).
pub(crate) fn ensure_vm_containers(
    project: &str,
    state_dir: &Path,
    config_dir: &Path,
    vm_key: &str,
    compose_files: &[String],
    containers: &BTreeMap<String, ContainerConfig>,
    claims: &BTreeMap<String, crate::controllers::ClaimConfig>,
) -> Result<(), String> {
    if compose_files.is_empty() && containers.is_empty() {
        return Ok(());
    }
    let bindings = bindings::for_vm(vm_key, claims);
    let mut known = containers.keys().cloned().collect::<BTreeSet<_>>();
    if !bindings.is_empty() {
        for file in compose_files {
            known.extend(bindings::compose_services(&config_dir.join(file))?);
        }
        for container in bindings.keys() {
            if !known.contains(container) {
                return Err(format!("binding consumer {vm_key}/{container} does not name a declared container or Compose service"));
            }
        }
    }
    let (context, ssh_command) = docker_session(project, state_dir, vm_key)?;
    let override_dir = project_docker_dir(state_dir, project).join("compose-bindings");
    for compose_file in compose_files {
        ensure_compose_file(
            &context,
            &ssh_command,
            config_dir,
            vm_key,
            compose_file,
            &bindings,
            &override_dir,
        )?;
    }
    for (name, container) in containers {
        ensure_one_container(
            &context,
            &ssh_command,
            config_dir,
            vm_key,
            name,
            container,
            bindings.get(name).map_or(&[], Vec::as_slice),
        )?;
    }
    Ok(())
}

/// Discover running containers owned by the declarative VM config or one of
/// its generated Compose projects and return their actual Docker-CIDR address.
pub(crate) fn collect_vm_container_dns(
    project: &str,
    state_dir: &Path,
    vm_key: &str,
    compose_files: &[String],
    docker_cidr: ipnet::Ipv4Net,
) -> Result<Vec<ContainerDNSAddress>, String> {
    let (context, ssh_command) = docker_session(project, state_dir, vm_key)?;
    let (code, stdout, stderr) =
        docker_output(&context, &ssh_command, &["ps".into(), "-q".into()])?;
    if code != 0 {
        return Err(format!("docker ps for DNS failed: {}", stderr.trim()));
    }
    let ids = stdout
        .lines()
        .map(str::trim)
        .filter(|id| !id.is_empty())
        .map(str::to_string)
        .collect::<Vec<_>>();
    if ids.is_empty() {
        return Ok(Vec::new());
    }
    let mut args = vec!["inspect".to_string()];
    args.extend(ids);
    let (code, stdout, stderr) = docker_output(&context, &ssh_command, &args)?;
    if code != 0 {
        return Err(format!("docker inspect for DNS failed: {}", stderr.trim()));
    }
    let mut inspected: JsonValue = serde_json::from_str(stdout.trim())
        .map_err(|error| format!("docker inspect DNS parse failed: {error}"))?;
    let compose_projects = compose_files
        .iter()
        .map(|path| compose_project_name(vm_key, path))
        .collect::<BTreeSet<_>>();
    validate_container_dns_names(&inspected, vm_key, &compose_projects)?;
    let missing =
        containers_missing_dns_bridge(&inspected, vm_key, &compose_projects, docker_cidr)?;
    for id in &missing {
        let (code, _, stderr) = docker_output(
            &context,
            &ssh_command,
            &[
                "network".into(),
                "connect".into(),
                "bridge".into(),
                id.clone(),
            ],
        )?;
        if code != 0 && !stderr.to_ascii_lowercase().contains("already exists") {
            return Err(format!(
                "attach container {id} to managed Docker bridge for DNS failed: {}",
                stderr.trim()
            ));
        }
    }
    if !missing.is_empty() {
        let (code, stdout, stderr) = docker_output(&context, &ssh_command, &args)?;
        if code != 0 {
            return Err(format!(
                "docker re-inspect for DNS failed: {}",
                stderr.trim()
            ));
        }
        inspected = serde_json::from_str(stdout.trim())
            .map_err(|error| format!("docker re-inspect DNS parse failed: {error}"))?;
    }
    container_dns_from_inspect(&inspected, vm_key, &compose_projects, docker_cidr)
}

fn containers_missing_dns_bridge(
    inspected: &JsonValue,
    vm_key: &str,
    compose_projects: &BTreeSet<String>,
    docker_cidr: ipnet::Ipv4Net,
) -> Result<Vec<String>, String> {
    let values = inspected
        .as_array()
        .ok_or_else(|| "docker inspect DNS response must be an array".to_string())?;
    values
        .iter()
        .filter(|item| owned_running_container(item, vm_key, compose_projects))
        .filter(|item| docker_cidr_ip(item, docker_cidr).is_none())
        .map(|item| {
            item.get("Id")
                .and_then(JsonValue::as_str)
                .or_else(|| item.get("Name").and_then(JsonValue::as_str))
                .map(|value| value.trim_start_matches('/').to_string())
                .filter(|value| !value.is_empty())
                .ok_or_else(|| {
                    "stack container without Id or Name cannot get DNS bridge".to_string()
                })
        })
        .collect()
}

fn validate_container_dns_names(
    inspected: &JsonValue,
    vm_key: &str,
    compose_projects: &BTreeSet<String>,
) -> Result<(), String> {
    let values = inspected
        .as_array()
        .ok_or_else(|| "docker inspect DNS response must be an array".to_string())?;
    for item in values
        .iter()
        .filter(|item| owned_running_container(item, vm_key, compose_projects))
    {
        let _ = stack_container_dns_name(item)?;
    }
    Ok(())
}

fn owned_running_container(
    item: &JsonValue,
    vm_key: &str,
    compose_projects: &BTreeSet<String>,
) -> bool {
    let labels = item
        .pointer("/Config/Labels")
        .and_then(JsonValue::as_object);
    let declarative = labels
        .and_then(|labels| labels.get(LABEL_VM))
        .and_then(JsonValue::as_str)
        == Some(vm_key);
    let compose = labels
        .and_then(|labels| labels.get("com.docker.compose.project"))
        .and_then(JsonValue::as_str)
        .is_some_and(|project| compose_projects.contains(project));
    (declarative || compose)
        && item.pointer("/State/Running").and_then(JsonValue::as_bool) == Some(true)
}

fn docker_cidr_ip(item: &JsonValue, docker_cidr: ipnet::Ipv4Net) -> Option<Ipv4Addr> {
    item.pointer("/NetworkSettings/Networks")
        .and_then(JsonValue::as_object)
        .into_iter()
        .flat_map(|networks| networks.values())
        .filter_map(|network| network.get("IPAddress").and_then(JsonValue::as_str))
        .filter_map(|ip| ip.parse::<Ipv4Addr>().ok())
        .find(|ip| docker_cidr.contains(ip))
}

fn stack_container_dns_name(item: &JsonValue) -> Result<String, String> {
    let name = item
        .get("Name")
        .and_then(JsonValue::as_str)
        .unwrap_or("")
        .trim_start_matches('/')
        .to_ascii_lowercase();
    if !dns_host_label(&name) || name == "svc" {
        return Err(format!(
            "container {name:?} cannot be published in DNS; use a DNS label and never svc"
        ));
    }
    Ok(name)
}

fn container_dns_from_inspect(
    inspected: &JsonValue,
    vm_key: &str,
    compose_projects: &BTreeSet<String>,
    docker_cidr: ipnet::Ipv4Net,
) -> Result<Vec<ContainerDNSAddress>, String> {
    let values = inspected
        .as_array()
        .ok_or_else(|| "docker inspect DNS response must be an array".to_string())?;
    let mut records = Vec::new();
    for item in values {
        if !owned_running_container(item, vm_key, compose_projects) {
            continue;
        }
        let name = stack_container_dns_name(item)?;
        let ip = docker_cidr_ip(item, docker_cidr).ok_or_else(|| {
            format!("container {name:?} has no address in managed Docker CIDR {docker_cidr}")
        })?;
        records.push(ContainerDNSAddress { name, ip });
    }
    records.sort_by(|left, right| left.name.cmp(&right.name).then(left.ip.cmp(&right.ip)));
    records.dedup();
    Ok(records)
}

fn dns_host_label(value: &str) -> bool {
    (1..=63).contains(&value.len())
        && value.bytes().enumerate().all(|(index, byte)| {
            byte.is_ascii_lowercase() || byte.is_ascii_digit() || (index > 0 && byte == b'-')
        })
        && value
            .as_bytes()
            .last()
            .is_some_and(u8::is_ascii_alphanumeric)
}

fn docker_session(
    project: &str,
    state_dir: &Path,
    vm_key: &str,
) -> Result<(String, String), String> {
    let context = ensure_context(project, state_dir, Some(vm_key))?;
    let private_key = project_docker_dir(state_dir, project).join("id_ed25519");
    let ssh_config = ssh_config_path(state_dir, project);
    let ssh_command = format!(
        "ssh -F \"{}\" -i \"{}\" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new",
        ssh_config.display(),
        private_key.display()
    );
    Ok((context, ssh_command))
}

fn compose_project_name(vm_key: &str, compose_file: &str) -> String {
    let stem = Path::new(compose_file)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("compose");
    let raw = format!("{vm_key}-{stem}");
    let mut out = String::with_capacity(raw.len());
    for (index, byte) in raw.bytes().enumerate() {
        let ok = byte.is_ascii_lowercase()
            || byte.is_ascii_digit()
            || (index > 0 && matches!(byte, b'-' | b'_'));
        if ok {
            out.push(byte as char);
        } else if byte.is_ascii_uppercase() {
            out.push((byte as char).to_ascii_lowercase());
        } else if !out.ends_with('-') {
            out.push('-');
        }
    }
    let trimmed = out.trim_matches('-');
    if trimmed.is_empty() {
        "vzctl".into()
    } else {
        trimmed.to_string()
    }
}

fn ensure_compose_file(
    context: &str,
    ssh_command: &str,
    config_dir: &Path,
    vm_key: &str,
    compose_file: &str,
    bindings: &bindings::ContainerBindings,
    override_dir: &Path,
) -> Result<(), String> {
    let path = if Path::new(compose_file).is_absolute() {
        PathBuf::from(compose_file)
    } else {
        config_dir.join(compose_file)
    };
    if !path.is_file() {
        return Err(format!("compose file not found: {}", path.display()));
    }
    let project_name = compose_project_name(vm_key, compose_file);
    let project_directory = path.parent().unwrap_or(config_dir).to_path_buf();
    let mut args = vec![
        "compose".into(),
        "-f".into(),
        path.display().to_string(),
        "-p".into(),
        project_name,
        "--project-directory".into(),
        project_directory.display().to_string(),
    ];
    if !bindings.is_empty() {
        let value = bindings::compose_override(&bindings::compose_services(&path)?, bindings);
        if value["services"]
            .as_object()
            .is_some_and(|services| !services.is_empty())
        {
            fs::create_dir_all(override_dir).map_err(|error| error.to_string())?;
            fs::set_permissions(override_dir, fs::Permissions::from_mode(0o700))
                .map_err(|error| error.to_string())?;
            let key = format!(
                "{:x}",
                Sha256::digest(format!("{vm_key}:{}", path.display()))
            );
            let override_path = override_dir.join(format!("{key}.json"));
            fs::write(
                &override_path,
                serde_json::to_vec(&value).map_err(|error| error.to_string())?,
            )
            .map_err(|error| error.to_string())?;
            args.extend(["-f".into(), override_path.display().to_string()]);
        }
    }
    args.extend(["up".into(), "-d".into()]);
    let (code, _stdout, stderr) = docker_output(context, ssh_command, &args)?;
    if code != 0 {
        return Err(format!(
            "docker compose up failed for {}: {}",
            path.display(),
            stderr.trim()
        ));
    }
    Ok(())
}

fn ensure_one_container(
    context: &str,
    ssh_command: &str,
    config_dir: &Path,
    vm_key: &str,
    name: &str,
    container: &ContainerConfig,
    bindings: &[String],
) -> Result<(), String> {
    let resolved_volumes = bindings::with_mounts(
        resolve_container_volumes(&container.volumes, config_dir)?,
        bindings,
    )?;
    let hash = container_config_hash(container, &resolved_volumes);
    let inspect = inspect_container(context, ssh_command, name)?;
    match inspect {
        None => create_container(
            context,
            ssh_command,
            vm_key,
            name,
            container,
            &resolved_volumes,
            &hash,
        ),
        Some(info) => {
            let managed = info
                .pointer("/Config/Labels")
                .and_then(|labels| labels.get(LABEL_MANAGED))
                .and_then(|v| v.as_str())
                == Some("true");
            if !managed {
                return Err(format!(
                    "container {name:?} exists but is not vzctl-managed; rename it or remove it"
                ));
            }
            let existing_hash = info
                .pointer("/Config/Labels")
                .and_then(|labels| labels.get(LABEL_HASH))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let running = info
                .pointer("/State/Running")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            if existing_hash == hash {
                if running {
                    return Ok(());
                }
                let (code, _stdout, stderr) =
                    docker_output(context, ssh_command, &["start".into(), name.into()])?;
                if code != 0 {
                    return Err(format!("docker start {name:?} failed: {}", stderr.trim()));
                }
                return Ok(());
            }
            let (code, _stdout, stderr) = docker_output(
                context,
                ssh_command,
                &["rm".into(), "-f".into(), name.into()],
            )?;
            if code != 0 {
                return Err(format!("docker rm {name:?} failed: {}", stderr.trim()));
            }
            create_container(
                context,
                ssh_command,
                vm_key,
                name,
                container,
                &resolved_volumes,
                &hash,
            )
        }
    }
}

fn inspect_container(
    context: &str,
    ssh_command: &str,
    name: &str,
) -> Result<Option<JsonValue>, String> {
    let (code, stdout, stderr) =
        docker_output(context, ssh_command, &["inspect".into(), name.into()])?;
    if code != 0 {
        let err = stderr.to_lowercase();
        if err.contains("no such object") || err.contains("no such container") {
            return Ok(None);
        }
        return Err(format!("docker inspect {name:?} failed: {}", stderr.trim()));
    }
    let value: JsonValue = serde_json::from_str(stdout.trim())
        .map_err(|error| format!("docker inspect parse failed: {error}"))?;
    Ok(value
        .as_array()
        .and_then(|arr| arr.first().cloned())
        .or(Some(value)))
}

fn create_container(
    context: &str,
    ssh_command: &str,
    vm_key: &str,
    name: &str,
    container: &ContainerConfig,
    resolved_volumes: &[String],
    hash: &str,
) -> Result<(), String> {
    let args = build_run_args(vm_key, name, container, resolved_volumes, hash);
    let (code, _stdout, stderr) = docker_output(context, ssh_command, &args)?;
    if code != 0 {
        return Err(format!("docker run {name:?} failed: {}", stderr.trim()));
    }
    Ok(())
}

pub(crate) fn build_run_args(
    vm_key: &str,
    name: &str,
    container: &ContainerConfig,
    resolved_volumes: &[String],
    hash: &str,
) -> Vec<String> {
    let mut args = vec!["run".into(), "-d".into(), "--name".into(), name.into()];
    args.push("--label".into());
    args.push(format!("{LABEL_MANAGED}=true"));
    args.push("--label".into());
    args.push(format!("{LABEL_VM}={vm_key}"));
    args.push("--label".into());
    args.push(format!("{LABEL_HASH}={hash}"));
    if let Some(restart) = &container.restart {
        args.push("--restart".into());
        args.push(restart.clone());
    }
    if let Some(workdir) = &container.workdir {
        args.push("--workdir".into());
        args.push(workdir.clone());
    }
    if let Some(user) = &container.user {
        args.push("--user".into());
        args.push(user.clone());
    }
    for (key, value) in &container.env {
        args.push("-e".into());
        args.push(format!("{key}={value}"));
    }
    for port in &container.ports {
        args.push("-p".into());
        args.push(port.clone());
    }
    for volume in resolved_volumes {
        let parts = volume.split(':').collect::<Vec<_>>();
        if parts.len() == 3
            && parts[0].starts_with("/var/lib/vzctl/bindings/")
            && parts[1].starts_with("/run/vzctl/bindings/")
            && parts[2] == "ro"
        {
            args.push("--mount".into());
            args.push(format!(
                "type=bind,src={},dst={},readonly",
                parts[0], parts[1]
            ));
        } else {
            args.push("-v".into());
            args.push(volume.clone());
        }
    }
    args.push(container.image.clone());
    args.extend(container.command.iter().cloned());
    args
}

pub(crate) fn resolve_container_volumes(
    volumes: &[String],
    config_dir: &Path,
) -> Result<Vec<String>, String> {
    let mut out = Vec::with_capacity(volumes.len());
    for raw in volumes {
        let parts = raw.split(':').collect::<Vec<_>>();
        if parts.len() < 2 {
            return Err(format!("invalid volume {raw:?}"));
        }
        let host = parts[0];
        let host_path = if Path::new(host).is_absolute() {
            PathBuf::from(host)
        } else {
            config_dir.join(host)
        };
        let mut rebuilt = host_path.display().to_string();
        for part in &parts[1..] {
            rebuilt.push(':');
            rebuilt.push_str(part);
        }
        out.push(rebuilt);
    }
    Ok(out)
}

pub(crate) fn container_config_hash(
    container: &ContainerConfig,
    resolved_volumes: &[String],
) -> String {
    let payload = json!({
        "image": container.image,
        "ports": container.ports,
        "env": container.env,
        "volumes": resolved_volumes,
        "restart": container.restart,
        "command": container.command,
        "workdir": container.workdir,
        "user": container.user,
    });
    let bytes = serde_json::to_vec(&payload).unwrap_or_default();
    let digest = Sha256::digest(&bytes);
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn docker_output(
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

#[derive(Debug)]
pub(crate) struct DoctorDockerCheck {
    pub(crate) id: &'static str,
    pub(crate) ok: bool,
    pub(crate) message: String,
    pub(crate) details: JsonValue,
}

/// Pings every managed Docker context whose project Docker VM runs.
///
/// Stopped projects are a normal state: their contexts are listed as
/// `stopped` and never turn the check into a warning. Without a supervisor
/// inventory every context is pinged.
pub(crate) fn doctor_check(state_dir: &Path) -> DoctorDockerCheck {
    if !docker_binary_available() {
        return DoctorDockerCheck {
            id: "docker.cli",
            ok: false,
            message: "docker CLI not found on PATH".into(),
            details: json!({ "available": false }),
        };
    }
    let projects = state_dir.join("projects");
    let Ok(entries) = fs::read_dir(&projects) else {
        return DoctorDockerCheck {
            id: "docker.context",
            ok: true,
            message: "no managed docker contexts".into(),
            details: json!({ "contexts": [] }),
        };
    };
    let mut contexts = Vec::new();
    let mut stopped = Vec::new();
    let mut failed = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let project = name.to_string_lossy();
        let docker_dir = entry.path().join("docker");
        if !docker_dir.join("id_ed25519").exists() {
            continue;
        }
        let context = context_name(&project);
        if transport::docker_vm_running(&project, state_dir) == Some(false) {
            stopped.push(context);
            continue;
        }
        contexts.push(context.clone());
        if let Err(error) = context_ping(&project) {
            failed.push(json!({ "context": context, "error": error }));
        }
    }
    let details = json!({ "contexts": contexts, "stopped": stopped });
    if failed.is_empty() {
        DoctorDockerCheck {
            id: "docker.context",
            ok: true,
            message: docker_context_summary(contexts.len(), stopped.len()),
            details,
        }
    } else {
        let mut details = details;
        details["failures"] = json!(failed);
        DoctorDockerCheck {
            id: "docker.context",
            ok: false,
            message: format!("{} docker context(s) unreachable", failed.len()),
            details,
        }
    }
}

fn docker_context_summary(reachable: usize, stopped: usize) -> String {
    match (reachable, stopped) {
        (0, 0) => "no managed docker contexts".into(),
        (reachable, 0) => format!("{reachable} docker context(s) reachable"),
        (0, stopped) => format!("{stopped} docker context(s) skipped (project stopped)"),
        (reachable, stopped) => {
            format!("{reachable} docker context(s) reachable, {stopped} skipped (project stopped)")
        }
    }
}

#[cfg(test)]
mod tests {
    use super::cli::{
        envelope, parse_docker_args, parse_ndjson_containers, DockerOp, OutputFormat,
    };
    use super::*;

    #[test]
    fn container_dns_uses_owned_running_containers_inside_docker_cidr() {
        let inspected = json!([
            {
                "Name": "/api",
                "Config": {"Labels": {"vzctl.dev/vm": "docker"}},
                "State": {"Running": true},
                "NetworkSettings": {"Networks": {"bridge": {"IPAddress": "10.95.0.10"}}}
            },
            {
                "Name": "/docker-app-web-1",
                "Config": {"Labels": {"com.docker.compose.project": "docker-app"}},
                "State": {"Running": true},
                "NetworkSettings": {"Networks": {"bridge": {"IPAddress": "10.95.0.11"}}}
            },
            {
                "Name": "/manual",
                "Config": {"Labels": {}},
                "State": {"Running": true},
                "NetworkSettings": {"Networks": {"bridge": {"IPAddress": "10.95.0.12"}}}
            },
            {
                "Name": "/stopped",
                "Config": {"Labels": {"vzctl.dev/vm": "docker"}},
                "State": {"Running": false},
                "NetworkSettings": {"Networks": {"bridge": {"IPAddress": "10.95.0.13"}}}
            }
        ]);
        let records = container_dns_from_inspect(
            &inspected,
            "docker",
            &["docker-app".to_string()].into_iter().collect(),
            "10.95.0.0/24".parse().unwrap(),
        )
        .unwrap();

        assert_eq!(
            records,
            [
                ContainerDNSAddress {
                    name: "api".into(),
                    ip: "10.95.0.10".parse().unwrap()
                },
                ContainerDNSAddress {
                    name: "docker-app-web-1".into(),
                    ip: "10.95.0.11".parse().unwrap(),
                },
            ]
        );
    }

    #[test]
    fn container_dns_rejects_reserved_svc_name() {
        let inspected = json!([{
            "Name": "/svc",
            "Config": {"Labels": {"vzctl.dev/vm": "docker"}},
            "State": {"Running": true},
            "NetworkSettings": {"Networks": {"bridge": {"IPAddress": "10.95.0.10"}}}
        }]);

        let error = container_dns_from_inspect(
            &inspected,
            "docker",
            &BTreeSet::new(),
            "10.95.0.0/24".parse().unwrap(),
        )
        .unwrap_err();

        assert!(error.contains("never svc"));
    }

    #[test]
    fn compose_container_without_managed_bridge_is_selected_for_attachment() {
        let inspected = json!([{
            "Id": "abc123",
            "Name": "/docker-app-web-1",
            "Config": {"Labels": {"com.docker.compose.project": "docker-app"}},
            "State": {"Running": true},
            "NetworkSettings": {"Networks": {"docker-app_default": {"IPAddress": "172.30.0.2"}}}
        }]);
        let projects = ["docker-app".to_string()].into_iter().collect();

        assert_eq!(
            containers_missing_dns_bridge(
                &inspected,
                "docker",
                &projects,
                "10.95.0.0/24".parse().unwrap()
            )
            .unwrap(),
            ["abc123"]
        );
        let error = container_dns_from_inspect(
            &inspected,
            "docker",
            &projects,
            "10.95.0.0/24".parse().unwrap(),
        )
        .unwrap_err();
        assert!(error.contains("no address in managed Docker CIDR"));
    }

    #[test]
    fn docker_context_summary_keeps_stopped_projects_neutral() {
        assert_eq!(docker_context_summary(0, 0), "no managed docker contexts");
        assert_eq!(
            docker_context_summary(2, 0),
            "2 docker context(s) reachable"
        );
        assert_eq!(
            docker_context_summary(0, 2),
            "2 docker context(s) skipped (project stopped)"
        );
        assert_eq!(
            docker_context_summary(1, 1),
            "1 docker context(s) reachable, 1 skipped (project stopped)"
        );
    }

    #[test]
    fn context_and_host_names() {
        assert_eq!(context_name("edge-dmz"), "vzctl-edge-dmz");
        assert_eq!(ssh_hostname("edge-dmz"), "docker.svc.edge-dmz.vz.test");
    }

    #[test]
    fn merge_appends_packages_and_keeps_system_hostname() {
        let system = serde_yaml::from_str::<YamlValue>(
            r#"
hostname: docker
users: [{name: vzctl}]
packages: [ca-certificates]
"#,
        )
        .unwrap();
        let user = serde_yaml::from_str::<YamlValue>(
            r#"
hostname: override
packages: [docker.io]
runcmd: [[systemctl, enable, --now, docker]]
"#,
        )
        .unwrap();
        let merged = merge_cloud_config(system, Some(user));
        let map = merged.as_mapping().unwrap();
        assert_eq!(
            map.get(YamlValue::String("hostname".into()))
                .and_then(YamlValue::as_str),
            Some("docker")
        );
        let packages = map
            .get(YamlValue::String("packages".into()))
            .and_then(YamlValue::as_sequence)
            .unwrap();
        assert_eq!(packages.len(), 2);
    }

    #[test]
    fn parse_ps_all_and_format_json() {
        let parsed = parse_docker_args(
            ["--project", "edge-dmz", "ps", "--all", "--format", "json"]
                .into_iter()
                .map(String::from)
                .collect(),
        )
        .unwrap();
        assert_eq!(parsed.project.as_deref(), Some("edge-dmz"));
        assert_eq!(parsed.format, OutputFormat::Json);
        assert_eq!(parsed.op, DockerOp::Ps { all: true });
    }

    #[test]
    fn parse_inspect_and_lifecycle() {
        let inspect = parse_docker_args(
            ["inspect", "abc123", "--format", "json"]
                .into_iter()
                .map(String::from)
                .collect(),
        )
        .unwrap();
        assert_eq!(
            inspect.op,
            DockerOp::Inspect {
                id: "abc123".into()
            }
        );

        let stop = parse_docker_args(
            ["--project", "p", "stop", "cid"]
                .into_iter()
                .map(String::from)
                .collect(),
        )
        .unwrap();
        assert_eq!(stop.op, DockerOp::Stop { id: "cid".into() });
    }

    #[test]
    fn parse_run_accepts_project_after_verb() {
        let parsed = parse_docker_args(
            [
                "run",
                "--project",
                "edge-dmz",
                "--image",
                "nginx:alpine",
                "--format",
                "json",
            ]
            .into_iter()
            .map(String::from)
            .collect(),
        )
        .unwrap();
        assert_eq!(parsed.project.as_deref(), Some("edge-dmz"));
        assert_eq!(parsed.format, OutputFormat::Json);
        assert_eq!(
            parsed.op,
            DockerOp::Run {
                image: "nginx:alpine".into(),
                name: None,
                env: vec![],
                ports: vec![],
                cmd: vec![],
            }
        );
    }

    #[test]
    fn parse_run_with_flags_and_cmd() {
        let parsed = parse_docker_args(
            [
                "run",
                "--image",
                "nginx:alpine",
                "--name",
                "web",
                "-e",
                "FOO=bar",
                "-p",
                "8080:80",
                "--",
                "nginx",
                "-g",
                "daemon off;",
            ]
            .into_iter()
            .map(String::from)
            .collect(),
        )
        .unwrap();
        assert_eq!(
            parsed.op,
            DockerOp::Run {
                image: "nginx:alpine".into(),
                name: Some("web".into()),
                env: vec!["FOO=bar".into()],
                ports: vec!["8080:80".into()],
                cmd: vec!["nginx".into(), "-g".into(), "daemon off;".into()],
            }
        );
    }

    #[test]
    fn parse_passthrough_with_double_dash() {
        let parsed = parse_docker_args(
            ["--project", "p", "--", "compose", "version"]
                .into_iter()
                .map(String::from)
                .collect(),
        )
        .unwrap();
        assert_eq!(
            parsed.op,
            DockerOp::Passthrough(vec!["compose".into(), "version".into()])
        );
    }

    #[test]
    fn parse_unknown_verb_is_passthrough() {
        let parsed =
            parse_docker_args(["compose", "ps"].into_iter().map(String::from).collect()).unwrap();
        assert_eq!(
            parsed.op,
            DockerOp::Passthrough(vec!["compose".into(), "ps".into()])
        );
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

    #[test]
    fn ndjson_containers_normalize_fields() {
        let stdout = r#"{"ID":"abcd1234","Names":"web","Image":"nginx","Status":"Up 1s","State":"running","Ports":"80/tcp","Command":"\"nginx\"","NetworkSettings":{"Networks":{"bridge":{"IPAddress":"172.17.0.2"}}}}
{"ID":"efgh5678","Names":"db","Image":"postgres","Status":"Exited","State":"exited","Ports":"","Command":"\"postgres\""}
"#;
        let containers = parse_ndjson_containers(stdout);
        assert_eq!(containers.len(), 2);
        assert_eq!(containers[0]["id"], "abcd1234");
        assert_eq!(containers[0]["names"], "web");
        assert_eq!(containers[0]["ip"], "172.17.0.2");
        assert_eq!(containers[1]["state"], "exited");
        assert_eq!(containers[1]["ip"], "");
    }

    #[test]
    fn envelope_shape_for_ps() {
        let body = envelope(
            "docker.ps",
            "ok",
            0,
            json!({
                "message": "1 container(s)",
                "project": "edge-dmz",
                "containers": [{"id": "abc", "names": "web"}],
            }),
        );
        let value: JsonValue = serde_json::from_str(&body).unwrap();
        assert_eq!(value["apiVersion"], API_VERSION);
        assert_eq!(value["command"], "docker.ps");
        assert_eq!(value["status"], "ok");
        assert_eq!(value["summary"]["containers"].as_array().unwrap().len(), 1);
    }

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

    #[test]
    fn container_hash_and_run_args_are_stable() {
        let mut env = BTreeMap::new();
        env.insert("FOO".into(), "bar".into());
        let container = ContainerConfig {
            image: "redis:7".into(),
            ports: vec!["6379:6379".into()],
            env,
            volumes: vec!["./data:/data".into()],
            restart: Some("unless-stopped".into()),
            command: vec!["redis-server".into()],
            workdir: None,
            user: None,
        };
        let volumes = resolve_container_volumes(&container.volumes, Path::new("/stack")).unwrap();
        assert_eq!(volumes, vec!["/stack/./data:/data".to_string()]);
        let hash = container_config_hash(&container, &volumes);
        assert_eq!(hash.len(), 64);
        assert_eq!(hash, container_config_hash(&container, &volumes));

        let args = build_run_args("docker", "redis", &container, &volumes, &hash);
        assert!(args.windows(2).any(|w| w[0] == "--name" && w[1] == "redis"));
        assert!(args
            .windows(2)
            .any(|w| w[0] == "--label" && w[1] == "vzctl.dev/managed=true"));
        assert!(args
            .windows(2)
            .any(|w| w[0] == "--label" && w[1] == format!("vzctl.dev/hash={hash}")));
        assert!(args.windows(2).any(|w| w[0] == "-e" && w[1] == "FOO=bar"));
        assert!(args.ends_with(&["redis:7".into(), "redis-server".into()][..]));
    }

    #[test]
    fn compose_project_name_sanitizes() {
        assert_eq!(
            compose_project_name("Docker", "apps/Api/compose.yaml"),
            "docker-compose"
        );
    }
}
