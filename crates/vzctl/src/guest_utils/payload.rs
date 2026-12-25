use super::{
    bundle_id, content_fingerprint, GuestUtilsBundle, GuestUtilsError, AGENT_SYSTEMD_UNIT,
    INSTALL_AGENT_SCRIPT,
};
use sha2::{Digest, Sha256};
use std::{
    fs,
    path::{Path, PathBuf},
};
use tempfile::{Builder, TempDir};

const AGENT_BINARY: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/vzctl-agent"));
const AGENT_VERSION: &str = env!("VZCTL_BUILT_AGENT_VERSION");
pub(super) const INIT_FILES: &[(&str, &[u8])] = &[
    ("vzctl-agent.service", AGENT_SYSTEMD_UNIT.as_bytes()),
    (
        "vzctl-agent.path",
        include_bytes!("../../../../guest-agent/systemd/vzctl-agent.path"),
    ),
    (
        "vzctl-agent-tmpfiles.conf",
        include_bytes!("../../../../guest-agent/systemd/vzctl-agent-tmpfiles.conf"),
    ),
    (
        "vzctl-agent.openrc",
        include_bytes!("../../../../guest-agent/openrc/vzctl-agent"),
    ),
];

pub fn agent_version_string() -> Result<String, GuestUtilsError> {
    if std::env::var("VZCTL_AGENT_VERSION").is_ok_and(|value| value.trim() != AGENT_VERSION) {
        return Err(GuestUtilsError::new(format!(
            "VZCTL_AGENT_VERSION differs from embedded guest agent {AGENT_VERSION}; unset it or rebuild vzctl with the desired version"
        )));
    }
    Ok(AGENT_VERSION.to_owned())
}

fn cache_root(state_dir: &Path) -> Result<PathBuf, GuestUtilsError> {
    let root = state_dir.join("guest-utils");
    fs::create_dir_all(&root)
        .map_err(|error| GuestUtilsError::new(format!("create {}: {error}", root.display())))?;
    Ok(root)
}

/// Verified iwatch releases, shared by rollout and bake.
fn iwatch_cache(state_dir: &Path) -> PathBuf {
    state_dir.join("guest-utils").join("iwatch")
}

/// Stage exactly the payload the installer will deploy, together with the
/// iwatch release version it contains. The temporary directory also cleans up
/// interrupted builds or failed optional downloads.
fn stage_payload(
    parent: &Path,
    state_dir: &Path,
    version: &str,
    with_iwatch: bool,
) -> Result<(TempDir, Option<String>), GuestUtilsError> {
    let staging = Builder::new()
        .prefix("vzctl-guest-utils-")
        .tempdir_in(parent)
        .map_err(|error| {
            GuestUtilsError::new(format!(
                "create staging directory in {}: {error}",
                parent.display()
            ))
        })?;
    let write = |name: &str, bytes: &[u8]| {
        let path = staging.path().join(name);
        fs::write(&path, bytes)
            .map_err(|error| GuestUtilsError::new(format!("stage {}: {error}", path.display())))
    };
    write("vzctl-agent", AGENT_BINARY)?;
    for (name, bytes) in INIT_FILES {
        write(name, bytes)?;
    }
    write("install-agent", INSTALL_AGENT_SCRIPT.as_bytes())?;
    write(
        "image-metadata.json",
        format!("{{\"agent_version\":\"{version}\",\"protocol\":1,\"vsock_port\":21950}}\n")
            .as_bytes(),
    )?;
    let mut iwatch_version = None;
    if with_iwatch {
        let download = tempfile::tempdir_in(staging.path()).map_err(|error| {
            GuestUtilsError::new(format!("create iwatch staging directory: {error}"))
        })?;
        let binary = download.path().join("iwatch");
        match crate::iwatch_bin::stage_iwatch_binary(&iwatch_cache(state_dir), &binary) {
            Ok(staged) => {
                fs::rename(binary, staging.path().join("iwatch"))
                    .map_err(|error| GuestUtilsError::new(format!("stage iwatch: {error}")))?;
                iwatch_version = staged;
            }
            Err(err) if crate::iwatch_bin::iwatch_fetch_required() => return Err(err),
            Err(err) => eprintln!("warning: guest-utils bundle without iwatch: {err}"),
        }
    }
    Ok((staging, iwatch_version))
}

/// Exercise the same staging path used by apply before expensive source hooks.
/// Optional release discovery stays in apply; explicitly configured assets must stage.
pub fn preflight(state_dir: &Path) -> Result<(), GuestUtilsError> {
    let version = agent_version_string()?;
    stage_payload(
        &cache_root(state_dir)?,
        state_dir,
        &version,
        crate::iwatch_bin::iwatch_fetch_required(),
    )?;
    Ok(())
}

pub fn build_agent_staging(version: &str) -> Result<TempDir, GuestUtilsError> {
    stage_payload(&std::env::temp_dir(), &crate::state_dir(), version, true)
        .map(|(staging, _)| staging)
}

pub fn sha256_file(path: &Path) -> Result<String, GuestUtilsError> {
    let bytes = fs::read(path)
        .map_err(|error| GuestUtilsError::new(format!("read {}: {error}", path.display())))?;
    Ok(hex::encode(Sha256::digest(bytes)))
}

fn bundle_fingerprint(
    deploy_sha256: &str,
    binary_sha256: &str,
    iwatch_sha256: Option<&str>,
) -> String {
    let mut hasher = Sha256::new();
    hasher.update(deploy_sha256.as_bytes());
    hasher.update(binary_sha256.as_bytes());
    // A release tag alone does not establish that its optional binary was
    // downloaded. Recovery from a failed download must create a new rollout.
    match iwatch_sha256 {
        Some(sha256) => {
            hasher.update(b"\0iwatch:present\0");
            hasher.update(sha256.as_bytes());
        }
        None => hasher.update(b"\0iwatch:absent\0"),
    }
    hex::encode(hasher.finalize())
}

pub fn ensure_cached_bundle(state_dir: &Path) -> Result<GuestUtilsBundle, GuestUtilsError> {
    let version = agent_version_string()?;
    let root = cache_root(state_dir)?;
    let (staging, iwatch_version) = stage_payload(&root, state_dir, &version, true)?;
    let content = content_fingerprint(&version, iwatch_version.as_deref());
    let bundle = cache_staged_bundle(&root, &version, &content, staging)?;
    Ok(GuestUtilsBundle {
        iwatch_version,
        ..bundle
    })
}

pub(super) fn cache_staged_bundle(
    root: &Path,
    agent_version: &str,
    deploy_sha256: &str,
    staging: TempDir,
) -> Result<GuestUtilsBundle, GuestUtilsError> {
    let binary_sha256 = sha256_file(&staging.path().join("vzctl-agent"))?;
    let iwatch_binary = staging.path().join("iwatch");
    let iwatch_sha256 = iwatch_binary
        .is_file()
        .then(|| sha256_file(&iwatch_binary))
        .transpose()?;
    let bundle_sha256 = bundle_fingerprint(deploy_sha256, &binary_sha256, iwatch_sha256.as_deref());
    let id = bundle_id(agent_version, &bundle_sha256);
    let cache_dir = root.join(&id);
    // Concurrent applies publish only complete bundles. A losing writer drops its own staging.
    if let Err(error) = fs::rename(staging.path(), &cache_dir) {
        if !matches!(
            error.kind(),
            std::io::ErrorKind::AlreadyExists | std::io::ErrorKind::DirectoryNotEmpty
        ) {
            return Err(GuestUtilsError::new(format!(
                "publish guest-utils cache {}: {error}",
                cache_dir.display()
            )));
        }
    }
    Ok(GuestUtilsBundle {
        bundle_id: id,
        agent_version: agent_version.to_owned(),
        content_sha256: deploy_sha256.to_owned(),
        binary_sha256,
        iwatch_version: None,
        cache_dir,
    })
}
