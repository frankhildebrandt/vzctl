//! Declarative containers (`spec.vms.*.containers`), ensure-only.
use super::bindings;
use super::compose::ensure_compose_file;
use super::context::{docker_session, project_docker_dir};
use super::exec::docker_output;
use crate::config::{ComposeFile, ContainerConfig};
use serde_json::{json, Value as JsonValue};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

const LABEL_MANAGED: &str = "vzctl.dev/managed";
pub(super) const LABEL_VM: &str = "vzctl.dev/vm";
const LABEL_HASH: &str = "vzctl.dev/hash";

/// Ensure compose files + declarative containers for one docker-role VM (ensure-only).
pub(crate) fn ensure_vm_containers(
    project: &str,
    state_dir: &Path,
    config_dir: &Path,
    vm_key: &str,
    compose_files: &[ComposeFile],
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
            known.extend(bindings::compose_services(&config_dir.join(file.file()))?);
        }
        for container in bindings.keys() {
            if !known.contains(container) {
                return Err(format!("binding consumer {vm_key}/{container} does not name a declared container or Compose service"));
            }
        }
    }
    let (context, ssh_command) = docker_session(project, state_dir, vm_key)?;
    let override_dir = project_docker_dir(state_dir, project).join("compose-bindings");
    for compose in compose_files {
        ensure_compose_file(
            &context,
            &ssh_command,
            config_dir,
            vm_key,
            compose,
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
    args.push(container.image_ref(vm_key, name));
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
    let mut payload = json!({
        "image": container.image,
        "ports": container.ports,
        "env": container.env,
        "volumes": resolved_volumes,
        "restart": container.restart,
        "command": container.command,
        "workdir": container.workdir,
        "user": container.user,
    });
    // Only built containers carry `build`: hashes of image containers stay stable.
    if let Some(build) = &container.build {
        payload["build"] = json!(build);
    }
    let bytes = serde_json::to_vec(&payload).unwrap_or_default();
    let digest = Sha256::digest(&bytes);
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn container_hash_and_run_args_are_stable() {
        let mut env = BTreeMap::new();
        env.insert("FOO".into(), "bar".into());
        let container = ContainerConfig {
            image: Some("redis:7".into()),
            build: None,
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
        // Pinned pre-build hash: image containers must not be recreated by the upgrade.
        assert_eq!(
            hash,
            "12a39523b21b82aa7635e95a368256d76aa5f6639f207bd93255345cfe7ab2dd"
        );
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
}
