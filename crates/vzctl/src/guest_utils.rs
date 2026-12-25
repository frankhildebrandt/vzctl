use base64::Engine;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs;
use std::path::PathBuf;
use std::time::{Duration, Instant};
#[cfg(test)]
use std::time::{SystemTime, UNIX_EPOCH};

mod payload;
pub use payload::{
    agent_version_string, build_agent_staging, ensure_cached_bundle, preflight, sha256_file,
};

pub const VIRTIOFS_BIND_SCRIPT: &str = include_str!("../../../guest-agent/scripts/virtiofs-bind");
pub const ROUTER_APPLY_SCRIPT: &str = include_str!("../../../guest-agent/scripts/router-apply");
pub const MEMBER_ROUTES_SCRIPT: &str = include_str!("../../../guest-agent/scripts/member-routes");
pub const HOST_GATEWAY_SCRIPT: &str = include_str!("../../../guest-agent/scripts/host-gateway");
pub const CA_INJECT_SCRIPT: &str = include_str!("../../../guest-agent/scripts/ca-inject");
pub const INSTALL_AGENT_SCRIPT: &str = include_str!("../../../guest-agent/scripts/install-agent");
pub const AGENT_SYSTEMD_UNIT: &str =
    include_str!("../../../guest-agent/systemd/vzctl-agent.service");
pub const GUEST_MANIFEST_PATH: &str = "/var/lib/vzctl/utils.manifest.json";
pub const HOST_GATEWAY_GUEST_PATH: &str = "/usr/local/lib/vzctl/host-gateway";
pub const AGENT_BINARY_GUEST_PATH: &str = "/usr/local/sbin/vzctl-agent";
pub const AGENT_METADATA_GUEST_PATH: &str = "/usr/lib/vzctl-agent/image-metadata.json";

/// Agent payload files (name, mode) shared by bake staging, the guest-utils
/// cache and the NoCloud seed. `iwatch` is optional and may be absent.
pub const AGENT_PAYLOAD_FILES: &[(&str, &str)] = &[
    ("vzctl-agent", "0755"),
    ("vzctl-agent.service", "0644"),
    ("vzctl-agent.path", "0644"),
    ("vzctl-agent-tmpfiles.conf", "0644"),
    ("vzctl-agent.openrc", "0644"),
    ("image-metadata.json", "0644"),
    ("install-agent", "0755"),
    ("iwatch", "0755"),
];

const DEPLOY_HEREDOC: &str = "VZCTL_GUEST_UTILS_DEPLOY_EOF";
const CHUNK_SIZE: usize = 180 * 1024;
const AGENT_RESTART_POLL_SECS: u64 = 60;

#[derive(Debug, Clone)]
pub struct GuestFile {
    pub path: &'static str,
    pub content: String,
    pub mode: &'static str,
}

#[derive(Debug, Clone)]
pub struct GuestUtilsBundle {
    pub bundle_id: String,
    pub agent_version: String,
    pub content_sha256: String,
    pub binary_sha256: String,
    /// Staged iwatch release; `None` without iwatch or for a supplied binary.
    pub iwatch_version: Option<String>,
    pub cache_dir: PathBuf,
}

#[derive(Debug)]
pub struct GuestUtilsError {
    pub message: String,
}

impl GuestUtilsError {
    pub fn new(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
        }
    }
}

impl std::fmt::Display for GuestUtilsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.message)
    }
}

impl std::error::Error for GuestUtilsError {}

pub fn guest_deploy_files() -> Vec<GuestFile> {
    vec![
        GuestFile {
            path: "/usr/local/lib/vzctl/virtiofs-bind",
            content: VIRTIOFS_BIND_SCRIPT.to_string(),
            mode: "0755",
        },
        GuestFile {
            path: "/etc/sudoers.d/vzctl-virtiofs",
            content: "vzctl-agent ALL=(root) NOPASSWD: /usr/local/lib/vzctl/virtiofs-bind\n"
                .to_string(),
            mode: "0440",
        },
        GuestFile {
            path: "/usr/local/lib/vzctl/router-apply",
            content: ROUTER_APPLY_SCRIPT.to_string(),
            mode: "0755",
        },
        GuestFile {
            path: "/etc/sudoers.d/vzctl-router",
            content: "vzctl-agent ALL=(root) NOPASSWD: /usr/local/lib/vzctl/router-apply\n"
                .to_string(),
            mode: "0440",
        },
        GuestFile {
            path: "/usr/local/lib/vzctl/member-routes",
            content: MEMBER_ROUTES_SCRIPT.to_string(),
            mode: "0755",
        },
        GuestFile {
            path: "/etc/sudoers.d/vzctl-member-routes",
            content: "vzctl-agent ALL=(root) NOPASSWD: /usr/local/lib/vzctl/member-routes\n"
                .to_string(),
            mode: "0440",
        },
        // Runs through the broad vzctl-agent sudo rule below.
        GuestFile {
            path: HOST_GATEWAY_GUEST_PATH,
            content: HOST_GATEWAY_SCRIPT.to_string(),
            mode: "0755",
        },
        GuestFile {
            path: "/usr/local/lib/vzctl/ca-inject",
            content: CA_INJECT_SCRIPT.to_string(),
            mode: "0755",
        },
        GuestFile {
            path: "/etc/sudoers.d/vzctl-ca",
            content: "vzctl-agent ALL=(root) NOPASSWD: /usr/local/lib/vzctl/ca-inject\n"
                .to_string(),
            mode: "0440",
        },
        // F66: intentionally broad; see guest-agent-v1.md "Privilege model".
        GuestFile {
            path: "/etc/sudoers.d/vzctl-agent",
            content: "vzctl-agent ALL=(ALL) NOPASSWD:ALL\n".to_string(),
            mode: "0440",
        },
        GuestFile {
            path: "/etc/systemd/system/vzctl-agent.service",
            content: AGENT_SYSTEMD_UNIT.to_string(),
            mode: "0644",
        },
    ]
}

/// Fingerprint of everything a rollout deploys besides the binaries' bytes.
/// `iwatch_version` is the staged release, not a fresh lookup: an outage must
/// not look like new content.
pub fn content_fingerprint(agent_version: &str, iwatch_version: Option<&str>) -> String {
    let mut hasher = Sha256::new();
    hasher.update(agent_version.as_bytes());
    if let Some(iwatch_version) = iwatch_version {
        hasher.update(iwatch_version.as_bytes());
    }
    for file in guest_deploy_files() {
        hasher.update(file.path.as_bytes());
        hasher.update(file.content.as_bytes());
        hasher.update(file.mode.as_bytes());
    }
    for (name, bytes) in payload::INIT_FILES {
        hasher.update(name.as_bytes());
        hasher.update(bytes);
    }
    hasher.update(INSTALL_AGENT_SCRIPT.as_bytes());
    hex::encode(hasher.finalize())
}

pub fn bundle_id(agent_version: &str, content_sha256: &str) -> String {
    format!(
        "{}-{}",
        agent_version,
        &content_sha256[..content_sha256.len().min(12)]
    )
}

pub fn needs_update(guest_bundle_id: Option<&str>, host_bundle_id: &str) -> bool {
    guest_bundle_id != Some(host_bundle_id)
}

/// Script that atomically installs one of the bundled text files, which never
/// contain the heredoc delimiter. Guests without OpenRC lack /etc/init.d, so the
/// target directory is created first.
fn deploy_file_shell(path: &str, mode: &str, content: &str) -> String {
    format!(
        "set -eu\ntarget={path}\nmkdir -p \"${{target%/*}}\"\ncat >\"$target.new\" <<'{DEPLOY_HEREDOC}'\n{content}\n{DEPLOY_HEREDOC}\nchmod {mode} \"$target.new\"\nmv -f \"$target.new\" \"$target\"\n",
        path = sh_escape(path),
        content = content,
        mode = mode,
    )
}

pub fn rollout_to_vm<F>(
    vm_id: &str,
    bundle: &GuestUtilsBundle,
    call: &mut F,
) -> Result<Value, GuestUtilsError>
where
    F: FnMut(&str, Value) -> Result<Value, String>,
{
    let guest_bundle_id = read_guest_bundle_id(vm_id, call)?;
    if !needs_update(guest_bundle_id.as_deref(), &bundle.bundle_id) {
        return Ok(json!({
            "vm_id": vm_id,
            "status": "unchanged",
            "bundle_id": bundle.bundle_id,
        }));
    }

    for file in guest_deploy_files() {
        deploy_guest_file(vm_id, &file, call)?;
    }

    let metadata = fs::read_to_string(bundle.cache_dir.join("image-metadata.json"))
        .map_err(|error| GuestUtilsError::new(error.to_string()))?;
    deploy_guest_file(
        vm_id,
        &GuestFile {
            path: AGENT_METADATA_GUEST_PATH,
            content: metadata,
            mode: "0644",
        },
        call,
    )?;

    let openrc = fs::read_to_string(bundle.cache_dir.join("vzctl-agent.openrc"))
        .map_err(|error| GuestUtilsError::new(error.to_string()))?;
    deploy_guest_file(
        vm_id,
        &GuestFile {
            path: "/etc/init.d/vzctl-agent",
            content: openrc,
            mode: "0755",
        },
        call,
    )?;

    deploy_agent_binary(vm_id, bundle, call)?;
    deploy_iwatch_binary(vm_id, bundle, call)?;
    let restart_requested = Instant::now();
    restart_agent(vm_id, call)?;
    wait_for_agent(vm_id, &bundle.agent_version, restart_requested, call)?;

    let manifest = json!({
        "bundle_id": bundle.bundle_id,
        "agent_version": bundle.agent_version,
        "iwatch_version": bundle.iwatch_version,
        "content_sha256": bundle.content_sha256,
        "binary_sha256": bundle.binary_sha256,
        "updated_at": time::OffsetDateTime::now_utc()
            .format(&time::format_description::well_known::Rfc3339)
            .unwrap_or_else(|_| "unknown".to_string()),
    });
    deploy_guest_file(
        vm_id,
        &GuestFile {
            path: GUEST_MANIFEST_PATH,
            content: serde_json::to_string_pretty(&manifest).unwrap_or_default() + "\n",
            mode: "0644",
        },
        call,
    )?;

    Ok(json!({
        "vm_id": vm_id,
        "status": "upgraded",
        "agent_restarted": true,
        "bundle_id": bundle.bundle_id,
        "agent_version": bundle.agent_version,
    }))
}

pub fn rollout_targets<F>(
    targets: &[String],
    bundle: &GuestUtilsBundle,
    call: &mut F,
) -> Result<Vec<Value>, GuestUtilsError>
where
    F: FnMut(&str, Value) -> Result<Value, String>,
{
    let snapshot = call("net.list", json!({})).map_err(GuestUtilsError::new)?;
    let mut results = Vec::new();
    let mut failures = Vec::new();
    for vm_id in targets {
        let result = rollout_to_vm(vm_id, bundle, call).and_then(|mut result| {
            result["host_address_moved"] = json!(move_host_addresses(vm_id, &snapshot, call)?);
            Ok(result)
        });
        match result {
            Ok(result) => results.push(result),
            Err(error) => failures.push(format!("{vm_id}: {error}")),
        }
    }
    if failures.is_empty() {
        Ok(results)
    } else {
        Err(GuestUtilsError::new(format!(
            "guest utils rollout failed: {}",
            failures.join("; ")
        )))
    }
}

/// Old and current Mac address of every vmnet `vm_id` is attached to. Guests
/// created before the Mac moved to the end of the network still use `.0`.
fn moved_host_addresses(vm_id: &str, snapshot: &Value) -> Vec<(String, String)> {
    let list = |key: &str| snapshot[key].as_array().cloned().unwrap_or_default();
    let networks = list("networks");
    list("attachments")
        .iter()
        .filter(|attachment| attachment["vm_id"] == vm_id)
        .filter_map(|attachment| {
            networks.iter().find(|network| {
                network["id"] == attachment["network_id"]
                    && network["backend"].as_str().unwrap_or("vmnet") == "vmnet"
            })
        })
        .filter_map(|network| network["cidr"].as_str()?.parse::<ipnet::Ipv4Net>().ok())
        .map(|cidr| {
            (
                cidr.network().to_string(),
                crate::network::host_gateway_address(cidr).to_string(),
            )
        })
        .collect()
}

/// Points default route and DNS of an existing guest at the current Mac
/// address. Works without guest networking (vsock) and is a no-op when done.
fn move_host_addresses<F>(
    vm_id: &str,
    snapshot: &Value,
    call: &mut F,
) -> Result<bool, GuestUtilsError>
where
    F: FnMut(&str, Value) -> Result<Value, String>,
{
    let mut moved = false;
    for (old, new) in moved_host_addresses(vm_id, snapshot) {
        let command = ["sudo", "-n", HOST_GATEWAY_GUEST_PATH, &old, &new];
        let command = command.map(str::to_string).to_vec();
        let (exit, stdout, stderr, _) = guest_exec(call, vm_id, command, None, 30_000)?;
        if exit != 0 {
            return Err(GuestUtilsError::new(format!(
                "cannot move host address {old} to {new} (exit {exit}): {}",
                stderr.trim()
            )));
        }
        moved |= stdout.contains("changed");
    }
    Ok(moved)
}

fn read_guest_bundle_id<F>(vm_id: &str, call: &mut F) -> Result<Option<String>, GuestUtilsError>
where
    F: FnMut(&str, Value) -> Result<Value, String>,
{
    let result = guest_exec(
        call,
        vm_id,
        vec![
            "sudo".into(),
            "-n".into(),
            "cat".into(),
            GUEST_MANIFEST_PATH.into(),
        ],
        None,
        10_000,
    );
    match result {
        Ok((0, stdout, _, _)) => {
            let manifest: Value = serde_json::from_str(stdout.trim()).unwrap_or(Value::Null);
            Ok(manifest["bundle_id"].as_str().map(str::to_string))
        }
        Ok((_, _, _, _)) => Ok(None),
        Err(_) => Ok(None),
    }
}

fn deploy_guest_file<F>(vm_id: &str, file: &GuestFile, call: &mut F) -> Result<(), GuestUtilsError>
where
    F: FnMut(&str, Value) -> Result<Value, String>,
{
    let script = deploy_file_shell(file.path, file.mode, &file.content);
    let (exit, _, stderr, truncated) = guest_exec(
        call,
        vm_id,
        vec!["sudo".into(), "-n".into(), "sh".into(), "-c".into(), script],
        None,
        60_000,
    )?;
    if exit != 0 || truncated {
        return Err(GuestUtilsError::new(format!(
            "deploy {} failed (exit {exit}): {}",
            file.path,
            stderr.trim()
        )));
    }
    Ok(())
}

fn deploy_agent_binary<F>(
    vm_id: &str,
    bundle: &GuestUtilsBundle,
    call: &mut F,
) -> Result<(), GuestUtilsError>
where
    F: FnMut(&str, Value) -> Result<Value, String>,
{
    let binary_path = bundle.cache_dir.join("vzctl-agent");
    let bytes = fs::read(&binary_path)
        .map_err(|error| GuestUtilsError::new(format!("read host agent binary: {error}")))?;
    deploy_guest_binary(
        vm_id,
        "/tmp/vzctl-agent.staging",
        AGENT_BINARY_GUEST_PATH,
        &bytes,
        &bundle.binary_sha256,
        "agent binary",
        call,
    )
}

fn deploy_iwatch_binary<F>(
    vm_id: &str,
    bundle: &GuestUtilsBundle,
    call: &mut F,
) -> Result<(), GuestUtilsError>
where
    F: FnMut(&str, Value) -> Result<Value, String>,
{
    let binary_path = bundle.cache_dir.join("iwatch");
    if !binary_path.is_file() {
        return Ok(());
    }
    let bytes = fs::read(&binary_path)
        .map_err(|error| GuestUtilsError::new(format!("read host iwatch binary: {error}")))?;
    deploy_guest_binary(
        vm_id,
        "/tmp/iwatch.staging",
        crate::iwatch_bin::IWATCH_GUEST_PATH,
        &bytes,
        &hex::encode(Sha256::digest(&bytes)),
        "iwatch binary",
        call,
    )
}

/// Copy a host binary onto the guest. Chunks are written as the agent user;
/// `sudo cat` is unsafe because Ubuntu sets `Defaults use_pty`, which corrupts
/// binary stdin (ICRNL/echo) and fails the SHA-256 check.
fn deploy_guest_binary<F>(
    vm_id: &str,
    staging: &str,
    target: &str,
    bytes: &[u8],
    expected_sha256: &str,
    label: &str,
    call: &mut F,
) -> Result<(), GuestUtilsError>
where
    F: FnMut(&str, Value) -> Result<Value, String>,
{
    let (exit, _, stderr, truncated) = guest_exec(
        call,
        vm_id,
        vec![
            "sudo".into(),
            "-n".into(),
            "rm".into(),
            "-f".into(),
            staging.into(),
        ],
        None,
        10_000,
    )?;
    if exit != 0 || truncated {
        return Err(GuestUtilsError::new(format!(
            "{label} staging cleanup failed (exit {exit}): {}",
            stderr.trim()
        )));
    }

    let staging_script = format!("cat >> {}", sh_escape(staging));
    for chunk in bytes.chunks(CHUNK_SIZE) {
        let encoded = base64::engine::general_purpose::STANDARD.encode(chunk);
        let (exit, _, stderr, truncated) = guest_exec(
            call,
            vm_id,
            vec!["sh".into(), "-c".into(), staging_script.clone()],
            Some(encoded),
            60_000,
        )?;
        if exit != 0 || truncated {
            return Err(GuestUtilsError::new(format!(
                "{label} chunk upload failed (exit {exit}): {}",
                stderr.trim()
            )));
        }
    }

    let install_script = format!(
        "set -eu\n\
staging={staging}\n\
target={target}\n\
backup={target}.bak\n\
expected={expected}\n\
actual=$(sha256sum \"$staging\" | awk '{{print $1}}')\n\
[ \"$actual\" = \"$expected\" ] || {{ echo \"sha256 mismatch: expected $expected got $actual\" >&2; exit 1; }}\n\
if [ -e \"$target\" ]; then cp -f \"$target\" \"$backup\" || true; fi\n\
chmod 0755 \"$staging\"\n\
mv -f \"$staging\" \"$target.new\"\n\
mv -f \"$target.new\" \"$target\"\n",
        staging = sh_escape(staging),
        target = sh_escape(target),
        expected = expected_sha256,
    );
    let (exit, _, stderr, truncated) = guest_exec(
        call,
        vm_id,
        vec![
            "sudo".into(),
            "-n".into(),
            "sh".into(),
            "-c".into(),
            install_script,
        ],
        None,
        60_000,
    )?;
    if exit != 0 || truncated {
        return Err(GuestUtilsError::new(format!(
            "{label} install failed (exit {exit}): {}",
            stderr.trim()
        )));
    }
    Ok(())
}

/// Restart the guest agent without waiting for the current vsock session to
/// survive the service stop. Foreground `systemctl restart` kills the agent
/// before the exec response can be written, which surfaces as "connection closed".
fn agent_restart_script() -> &'static str {
    r"set -eu
if [ -d /run/systemd/system ]; then
  systemctl daemon-reload
  ( systemctl restart vzctl-agent.service >/dev/null 2>&1 & )
elif [ -x /sbin/openrc-run ] && [ -x /etc/init.d/vzctl-agent ]; then
  ( /etc/init.d/vzctl-agent restart >/dev/null 2>&1 & )
else
  echo 'no supported init for vzctl-agent restart' >&2
  exit 1
fi
"
}

fn restart_agent<F>(vm_id: &str, call: &mut F) -> Result<(), GuestUtilsError>
where
    F: FnMut(&str, Value) -> Result<Value, String>,
{
    let script = agent_restart_script();
    match guest_exec(
        call,
        vm_id,
        vec![
            "sudo".into(),
            "-n".into(),
            "sh".into(),
            "-c".into(),
            script.to_string(),
        ],
        None,
        60_000,
    ) {
        Ok((exit, _, stderr, truncated)) => {
            if exit != 0 || truncated {
                return Err(GuestUtilsError::new(format!(
                    "agent restart failed (exit {exit}): {}",
                    stderr.trim()
                )));
            }
            Ok(())
        }
        Err(error) if error.message.contains("connection closed") => Ok(()),
        Err(error) => Err(error),
    }
}

fn wait_for_agent<F>(
    vm_id: &str,
    expected_version: &str,
    restart_requested: Instant,
    call: &mut F,
) -> Result<(), GuestUtilsError>
where
    F: FnMut(&str, Value) -> Result<Value, String>,
{
    let deadline = Instant::now() + Duration::from_secs(AGENT_RESTART_POLL_SECS);
    loop {
        // The previous process can still answer immediately after systemctl queues the restart.
        let fresh = call(
            "vm.agent.health",
            json!({ "vm_id": vm_id, "timeout_ms": 5_000 }),
        )
        .ok()
        .and_then(|health| health["uptime_ms"].as_u64())
        .is_some_and(|ms| Duration::from_millis(ms) <= restart_requested.elapsed());
        if fresh {
            if let Ok(version) = call(
                "vm.agent.version",
                json!({ "vm_id": vm_id, "timeout_ms": 5_000 }),
            ) {
                if version["agent_version"].as_str() == Some(expected_version) {
                    return Ok(());
                }
            }
        }
        if Instant::now() >= deadline {
            return Err(GuestUtilsError::new(format!(
                "agent did not become ready with version {expected_version} within {AGENT_RESTART_POLL_SECS}s"
            )));
        }
        std::thread::sleep(Duration::from_millis(500));
    }
}

fn guest_exec<F>(
    call: &mut F,
    vm_id: &str,
    cmd: Vec<String>,
    stdin_b64: Option<String>,
    timeout_ms: u64,
) -> Result<(u64, String, String, bool), GuestUtilsError>
where
    F: FnMut(&str, Value) -> Result<Value, String>,
{
    let mut params = json!({
        "vm_id": vm_id,
        "cmd": cmd,
        "timeout_ms": timeout_ms,
    });
    if let Some(stdin_b64) = stdin_b64 {
        params["stdin_b64"] = json!(stdin_b64);
    }
    let result = call("vm.exec", params).map_err(GuestUtilsError::new)?;
    Ok((
        result["exit"].as_u64().unwrap_or(1),
        result["stdout"].as_str().unwrap_or("").to_string(),
        result["stderr"].as_str().unwrap_or("").to_string(),
        result["truncated"].as_bool().unwrap_or(false),
    ))
}

fn sh_escape(value: &str) -> String {
    if value
        .chars()
        .all(|ch| ch.is_ascii_alphanumeric() || "/._-:+".contains(ch))
    {
        value.to_string()
    } else {
        format!("'{}'", value.replace('\'', "'\"'\"'"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct BundleCacheFixture(PathBuf);

    impl BundleCacheFixture {
        fn new() -> Self {
            static SEQUENCE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
            let path = std::env::temp_dir().join(format!(
                "vzctl-bundle-cache-{}-{}-{}",
                std::process::id(),
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap()
                    .as_nanos(),
                SEQUENCE.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
            ));
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }

        fn cache(&self, iwatch: Option<&[u8]>) -> GuestUtilsBundle {
            let staging = tempfile::tempdir_in(&self.0).unwrap();
            fs::write(staging.path().join("vzctl-agent"), b"same-agent-binary").unwrap();
            if let Some(bytes) = iwatch {
                fs::write(staging.path().join("iwatch"), bytes).unwrap();
            }
            payload::cache_staged_bundle(&self.0, "0.1.7", "same-deploy-fingerprint", staging)
                .unwrap()
        }
    }

    impl Drop for BundleCacheFixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn cached_bundle_recovers_iwatch_after_an_earlier_download_failure() {
        let fixture = BundleCacheFixture::new();
        let missing = fixture.cache(None);
        assert!(!missing.cache_dir.join("iwatch").exists());
        let recovered = fixture.cache(Some(b"verified-iwatch"));
        assert_ne!(missing.bundle_id, recovered.bundle_id);
        assert!(needs_update(Some(&missing.bundle_id), &recovered.bundle_id));
        assert_eq!(
            fs::read(recovered.cache_dir.join("iwatch")).unwrap(),
            b"verified-iwatch"
        );
        assert!(!missing.cache_dir.join("iwatch").exists());
    }

    #[test]
    fn cached_bundle_reuses_identical_iwatch_but_detects_changed_binary_bytes() {
        let fixture = BundleCacheFixture::new();
        let first = fixture.cache(Some(b"verified-iwatch"));
        let same = fixture.cache(Some(b"verified-iwatch"));
        assert_eq!(first.bundle_id, same.bundle_id);
        assert_eq!(first.cache_dir, same.cache_dir);
        assert!(!needs_update(Some(&first.bundle_id), &same.bundle_id));
        assert_eq!(
            fs::read(same.cache_dir.join("iwatch")).unwrap(),
            b"verified-iwatch"
        );
        let changed = fixture.cache(Some(b"new-iwatch-with-same-version-tag"));
        assert_ne!(same.bundle_id, changed.bundle_id);
        assert_eq!(
            fs::read(changed.cache_dir.join("iwatch")).unwrap(),
            b"new-iwatch-with-same-version-tag"
        );
    }

    #[test]
    fn optional_iwatch_absence_is_stable_and_never_deletes_guest_binary() {
        let fixture = BundleCacheFixture::new();
        let present = fixture.cache(Some(b"previous-iwatch"));
        let absent = fixture.cache(None);
        let absent_again = fixture.cache(None);
        assert_ne!(present.bundle_id, absent.bundle_id);
        assert_eq!(absent.bundle_id, absent_again.bundle_id);
        assert!(!needs_update(
            Some(&absent.bundle_id),
            &absent_again.bundle_id
        ));
        assert!(!absent.cache_dir.join("iwatch").exists());
        assert_eq!(
            fs::read(present.cache_dir.join("iwatch")).unwrap(),
            b"previous-iwatch"
        );
        deploy_iwatch_binary("demo/web", &absent, &mut |_, _| {
            panic!("optional absence must not upload, delete or mutate the guest")
        })
        .unwrap();
    }

    #[test]
    fn bundle_id_uses_version_and_hash_prefix() {
        let hash = "abcdef0123456789";
        assert_eq!(bundle_id("0.1.3", hash), "0.1.3-abcdef012345");
    }

    #[test]
    fn rollout_skips_when_bundle_matches() {
        let bundle = GuestUtilsBundle {
            bundle_id: "0.1.3-deadbeef".to_string(),
            agent_version: "0.1.3".to_string(),
            content_sha256: "abc".to_string(),
            binary_sha256: "def".to_string(),
            iwatch_version: None,
            cache_dir: PathBuf::from("/tmp"),
        };
        let mut calls = Vec::new();
        let result = rollout_to_vm("demo/web", &bundle, &mut |method, params| {
            calls.push((method.to_string(), params));
            if method == "vm.exec" {
                return Ok(json!({
                    "exit": 0,
                    "stdout": "{\"bundle_id\":\"0.1.3-deadbeef\"}",
                    "stderr": "",
                    "truncated": false,
                }));
            }
            Ok(json!({}))
        })
        .unwrap();
        assert_eq!(result["status"], "unchanged");
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0].0, "vm.exec");
    }

    #[test]
    fn existing_guests_move_to_the_current_host_address() {
        let snapshot = json!({
            "networks": [
                {"id": "demo/lan", "cidr": "10.90.0.0/24", "backend": "vmnet"},
                {"id": "demo/ctr", "cidr": "10.91.0.0/24", "backend": "docker"},
                {"id": "other/lan", "cidr": "10.92.0.0/24", "backend": "vmnet"},
            ],
            "attachments": [
                {"vm_id": "demo/web", "network_id": "demo/lan", "ip": "10.90.0.10"},
                {"vm_id": "demo/web", "network_id": "demo/ctr", "ip": "10.91.0.2"},
                {"vm_id": "other/web", "network_id": "other/lan", "ip": "10.92.0.10"},
            ],
        });
        let mut commands = Vec::new();
        let moved = move_host_addresses("demo/web", &snapshot, &mut |method, params| {
            assert_eq!(method, "vm.exec");
            commands.push(params["cmd"].clone());
            Ok(json!({"exit": 0, "stdout": "changed\n", "stderr": ""}))
        });
        assert!(moved.unwrap());
        assert_eq!(
            commands,
            [json!([
                "sudo",
                "-n",
                HOST_GATEWAY_GUEST_PATH,
                "10.90.0.0",
                "10.90.0.254"
            ])]
        );
        let failed = move_host_addresses("demo/web", &snapshot, &mut |_, _| {
            Ok(json!({"exit": 1, "stdout": "", "stderr": "read-only file system"}))
        });
        assert!(failed
            .unwrap_err()
            .message
            .contains("read-only file system"));
    }

    #[test]
    fn needs_update_compares_bundle_ids() {
        assert!(!needs_update(Some("0.1.3-deadbeef"), "0.1.3-deadbeef"));
        assert!(needs_update(Some("0.1.2-old"), "0.1.3-deadbeef"));
        assert!(needs_update(None, "0.1.3-deadbeef"));
    }

    #[test]
    fn agent_restart_prefers_systemd_over_openrc_initd() {
        let script = agent_restart_script();
        let systemd_at = script.find("/run/systemd/system").expect("systemd probe");
        let openrc_at = script
            .find("/etc/init.d/vzctl-agent")
            .expect("openrc fallback");
        assert!(systemd_at < openrc_at);
        assert!(script.contains("( systemctl restart vzctl-agent.service >/dev/null 2>&1 & )"));
        assert!(script.contains("( /etc/init.d/vzctl-agent restart >/dev/null 2>&1 & )"));
    }

    #[test]
    fn agent_binary_upload_pipes_raw_stdin_without_sudo() {
        let dir = std::env::temp_dir().join(format!("vzctl-agent-upload-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("vzctl-agent"), b"\x7fELFpayload").unwrap();
        let bundle = GuestUtilsBundle {
            bundle_id: "0.1.4-test".into(),
            agent_version: "0.1.4".into(),
            content_sha256: "abc".into(),
            binary_sha256: "def".into(),
            iwatch_version: None,
            cache_dir: dir.clone(),
        };
        let mut cat_argv = Vec::new();
        let _ = deploy_agent_binary("web", &bundle, &mut |_method, params| {
            if let Some(cmd) = params["cmd"].as_array() {
                let argv: Vec<String> = cmd
                    .iter()
                    .filter_map(Value::as_str)
                    .map(str::to_string)
                    .collect();
                if argv.iter().any(|arg| arg.contains("cat >>")) {
                    cat_argv.push(argv);
                }
            }
            Ok(json!({
                "exit": 0,
                "stdout": "",
                "stderr": "",
                "truncated": false,
            }))
        });
        let _ = fs::remove_dir_all(&dir);
        assert!(
            !cat_argv.is_empty(),
            "expected cat append, got {cat_argv:?}"
        );
        assert!(
            cat_argv
                .iter()
                .all(|argv| argv.first().map(String::as_str) == Some("sh")),
            "binary stdin must not go through sudo (use_pty), got {cat_argv:?}"
        );
        assert!(
            cat_argv.iter().all(|argv| argv
                .iter()
                .all(|arg| arg != "sudo" && !arg.contains("base64 -d"))),
            "stdin_b64 is already decoded; base64 -d would fail, got {cat_argv:?}"
        );
    }

    #[test]
    fn deploy_file_shell_uses_heredoc() {
        let script = deploy_file_shell("/tmp/test", "0755", "#!/bin/sh\necho hi\n");
        assert!(script.contains("echo hi"));
        assert!(script.contains("mkdir -p \"${target%/*}\"\n"));
        for file in guest_deploy_files() {
            let script = deploy_file_shell(file.path, file.mode, &file.content);
            assert_eq!(script.matches(DEPLOY_HEREDOC).count(), 2, "{}", file.path);
        }
    }

    /// Puts a `curl` first in `PATH` that serves one iwatch release from
    /// `dir` until `dir/offline` exists.
    fn fake_github(dir: &std::path::Path) -> std::ffi::OsString {
        use std::os::unix::fs::PermissionsExt;
        let script = format!(
            r#"#!/bin/sh
test ! -e {0}/offline || exit 7
out=
while test $# -gt 1; do
  test "$1" != -o || out=$2
  shift
done
case "$1" in
  */releases/latest) echo '{{"tag_name":"v1.0.0"}}' ;;
  *) cp "{0}/${{1##*/}}" "$out" ;;
esac
"#,
            dir.display()
        );
        fs::write(dir.join("curl"), script).unwrap();
        fs::set_permissions(dir.join("curl"), fs::Permissions::from_mode(0o755)).unwrap();
        fs::write(dir.join("iwatch"), b"released iwatch").unwrap();
        let archive = dir.join("iwatch_1.0.0_linux_arm64.tar.gz");
        let packed = std::process::Command::new("tar")
            .arg("-czf")
            .arg(&archive)
            .arg("-C")
            .arg(dir)
            .arg("iwatch")
            .status();
        assert!(packed.unwrap().success());
        let sha = sha256_file(&archive).unwrap();
        let entry = format!("{sha}  iwatch_1.0.0_linux_arm64.tar.gz\n");
        fs::write(dir.join("checksums.txt"), entry).unwrap();
        let previous = std::env::var_os("PATH").unwrap();
        let paths = std::iter::once(dir.to_path_buf()).chain(std::env::split_paths(&previous));
        std::env::set_var("PATH", std::env::join_paths(paths).unwrap());
        previous
    }

    #[test]
    fn github_outage_causes_no_rollout_but_first_download_does() {
        let _env = crate::test_env::lock();
        std::env::remove_var("VZCTL_IWATCH_BIN");
        std::env::remove_var("VZCTL_IWATCH_VERSION");
        let github = tempfile::tempdir().unwrap();
        let state = tempfile::tempdir().unwrap();
        let path = fake_github(github.path());
        let offline = github.path().join("offline");
        let bundle = || ensure_cached_bundle(state.path());
        fs::write(&offline, "").unwrap();
        let never_downloaded = bundle();
        fs::remove_file(&offline).unwrap();
        let online = bundle();
        fs::write(&offline, "").unwrap();
        let outage = bundle();
        fs::remove_file(&offline).unwrap();
        let recovered = bundle();
        std::env::set_var("PATH", path);

        let online = online.unwrap().bundle_id;
        assert_ne!(never_downloaded.unwrap().bundle_id, online);
        assert_eq!(outage.unwrap().bundle_id, online);
        assert_eq!(recovered.unwrap().bundle_id, online);
    }

    #[test]
    fn content_fingerprint_follows_agent_and_iwatch_version() {
        let first = content_fingerprint("0.1.3", Some("v1.0.0"));
        assert_eq!(first, content_fingerprint("0.1.3", Some("v1.0.0")));
        for (agent, iwatch) in [
            ("0.1.4", Some("v1.0.0")),
            ("0.1.3", Some("v1.0.1")),
            ("0.1.3", None),
        ] {
            assert_ne!(first, content_fingerprint(agent, iwatch));
        }
    }
}
