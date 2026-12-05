//! One declared container (`spec.vms.*.containers.<name>`): ensure it runs
//! the current config and image, or remove it.
use super::bindings;
use super::build::build_image;
use super::exec::DockerSession;
use crate::config::ContainerConfig;
use serde_json::{json, Value as JsonValue};
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};

pub(super) const LABEL_MANAGED: &str = "vzctl.dev/managed";
pub(super) const LABEL_VM: &str = "vzctl.dev/vm";
const LABEL_HASH: &str = "vzctl.dev/hash";
/// Config-relative build context of a container built from a Dockerfile.
pub(super) const LABEL_BUILD_CONTEXT: &str = "vzctl.dev/build-context";

/// What ensuring one container did.
#[derive(Debug, Eq, PartialEq)]
pub(super) enum EnsureOutcome {
    Unchanged,
    Started,
    Created,
    Recreated,
}

/// What removing one container did.
#[derive(Debug, Eq, PartialEq)]
pub(super) enum RemoveOutcome {
    Removed,
    Missing,
    /// A container of that name exists but this VM does not manage it.
    Foreign,
}

/// Build the image when declared, then create, start or recreate the
/// container so it runs the current config and image (ensure-only).
pub(super) fn ensure_container(
    session: &DockerSession,
    config_dir: &Path,
    vm_key: &str,
    name: &str,
    container: &ContainerConfig,
    bindings: &[String],
) -> Result<EnsureOutcome, String> {
    let volumes = bindings::with_mounts(
        resolve_container_volumes(&container.volumes, config_dir)?,
        bindings,
    )?;
    let image_id = match &container.build {
        Some(build) => Some(build_image(
            session,
            config_dir,
            &container.image_ref(vm_key, name),
            build,
        )?),
        None => None,
    };
    let hash = container_config_hash(container, &volumes, image_id.as_deref());
    let run = || {
        session.run(
            &format!("docker run {name:?}"),
            &build_run_args(vm_key, name, container, &volumes, &hash),
        )
    };
    let Some(info) = inspect_container(session, name)? else {
        run()?;
        return Ok(EnsureOutcome::Created);
    };
    if label(&info, LABEL_MANAGED) != Some("true") {
        return Err(format!(
            "container {name:?} exists but is not vzctl-managed; rename it or remove it"
        ));
    }
    if label(&info, LABEL_HASH) == Some(hash.as_str()) {
        if info.pointer("/State/Running").and_then(JsonValue::as_bool) == Some(true) {
            return Ok(EnsureOutcome::Unchanged);
        }
        session.run(
            &format!("docker start {name:?}"),
            &["start".into(), name.into()],
        )?;
        return Ok(EnsureOutcome::Started);
    }
    remove(session, name)?;
    run()?;
    Ok(EnsureOutcome::Recreated)
}

/// Remove `name` when this VM manages it; foreign containers stay in place.
pub(super) fn remove_container(
    session: &DockerSession,
    vm_key: &str,
    name: &str,
) -> Result<RemoveOutcome, String> {
    let Some(info) = inspect_container(session, name)? else {
        return Ok(RemoveOutcome::Missing);
    };
    if label(&info, LABEL_MANAGED) != Some("true") || label(&info, LABEL_VM) != Some(vm_key) {
        return Ok(RemoveOutcome::Foreign);
    }
    remove(session, name)?;
    Ok(RemoveOutcome::Removed)
}

fn remove(session: &DockerSession, name: &str) -> Result<(), String> {
    session
        .run(
            &format!("docker rm {name:?}"),
            &["rm".into(), "-f".into(), name.into()],
        )
        .map(|_| ())
}

fn label<'a>(info: &'a JsonValue, key: &str) -> Option<&'a str> {
    info.pointer("/Config/Labels")
        .and_then(|labels| labels.get(key))
        .and_then(JsonValue::as_str)
}

fn inspect_container(session: &DockerSession, name: &str) -> Result<Option<JsonValue>, String> {
    let (code, stdout, stderr) = session.output(&["inspect".into(), name.into()])?;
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
    if let Some(build) = &container.build {
        args.push("--label".into());
        args.push(format!("{LABEL_BUILD_CONTEXT}={}", build.context));
    }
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

/// Hash of everything a running container is created from. Built containers
/// add their build and resulting image ID, so a changed image recreates them;
/// hashes of image containers stay as before builds existed.
pub(crate) fn container_config_hash(
    container: &ContainerConfig,
    resolved_volumes: &[String],
    image_id: Option<&str>,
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
    if let Some(build) = &container.build {
        payload["build"] = json!(build);
    }
    if let Some(image_id) = image_id {
        payload["image_id"] = json!(image_id);
    }
    let bytes = serde_json::to_vec(&payload).unwrap_or_default();
    let digest = Sha256::digest(&bytes);
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;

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
        let hash = container_config_hash(&container, &volumes, None);
        // Pinned pre-build hash: image containers must not be recreated by the upgrade.
        assert_eq!(
            hash,
            "12a39523b21b82aa7635e95a368256d76aa5f6639f207bd93255345cfe7ab2dd"
        );
        assert_eq!(hash, container_config_hash(&container, &volumes, None));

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
    fn a_new_image_id_changes_the_hash_of_built_containers() {
        let container: ContainerConfig = serde_yaml::from_str("build: {context: api}\n").unwrap();
        let old = container_config_hash(&container, &[], Some("sha256:old"));
        assert_eq!(
            old,
            container_config_hash(&container, &[], Some("sha256:old"))
        );
        assert_ne!(
            old,
            container_config_hash(&container, &[], Some("sha256:new"))
        );
        let args = build_run_args("docker", "api", &container, &[], &old);
        assert_eq!(args.last().unwrap(), "vzctl.local/docker/api:latest");
        assert!(args
            .windows(2)
            .any(|w| w[0] == "--label" && w[1] == "vzctl.dev/build-context=api"));
    }
}
