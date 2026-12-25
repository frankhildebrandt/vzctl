//! Ephemeral Builder-VM backend for `image seal` / `image bake` on macOS.
//!
//! When local `virt-customize` is missing, vzctl boots a pinned Linux appliance
//! (root disk), attaches the target raw image as data disk, runs a cloud-init
//! runbook, and parses `VZCTL_BUILDER_RESULT` from the helper serial log.

mod runbook;

use crate::exit::{EXIT_IMAGE_CUSTOMIZE, EXIT_UNAVAILABLE};
use crate::failure::Failure;
use crate::{Check, CheckStatus};
use base64::{engine::general_purpose::STANDARD, Engine as _};
pub(crate) use runbook::{bake_runbook, seal_runbook, Runbook};
use runbook::{bootstrap_runbook, find_builder_result, BuilderResult, BUILDER_STAGING_DIR};
use serde_json::json;
use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const DEFAULT_TIMEOUT_SECS: u64 = 900;
const BOOTSTRAP_TIMEOUT: Duration = Duration::from_secs(1_800);
const BUILDER_RELEASE_TAG: &str = "builder-v1";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ImageBackendKind {
    Local,
    Builder,
}

/// True when local `virt-customize` and `qemu-img` both run.
fn local_backend_available() -> bool {
    let runs = |program: &Path| {
        Command::new(program)
            .arg("--version")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|status| status.success())
    };
    runs(Path::new("virt-customize"))
        && crate::hostbin::resolve("qemu-img").is_ok_and(|path| runs(&path))
}

/// Picks the backend from `VZCTL_IMAGE_BACKEND`, else local tools before the builder.
pub fn select_backend_kind() -> Result<ImageBackendKind, Failure> {
    let requested = std::env::var("VZCTL_IMAGE_BACKEND").unwrap_or_default();
    match requested.trim() {
        "builder" => Ok(ImageBackendKind::Builder),
        _ if local_backend_available() => Ok(ImageBackendKind::Local),
        "local" => Err(Failure::new(
            EXIT_UNAVAILABLE,
            "VZCTL_IMAGE_BACKEND=local requires virt-customize and qemu-img",
        )),
        _ => Ok(ImageBackendKind::Builder),
    }
}

fn builder_image_path(images_dir: &Path) -> PathBuf {
    images_dir.join("builder/vzctl-builder.raw")
}

fn resolve_builder_image(images_dir: &Path) -> Result<PathBuf, Failure> {
    if let Some(path) = std::env::var_os("VZCTL_BUILDER_IMAGE") {
        let path = PathBuf::from(path);
        if path.is_file() {
            return Ok(path);
        }
        return Err(Failure::new(
            EXIT_UNAVAILABLE,
            format!("VZCTL_BUILDER_IMAGE is not a file: {}", path.display()),
        ));
    }
    let cached = builder_image_path(images_dir);
    if cached.is_file() {
        verify_cached_sha256(&cached)?;
        return Ok(cached);
    }
    Err(Failure::new(
        EXIT_UNAVAILABLE,
        format!(
            "builder appliance missing at {} (and virt-customize unavailable). \
             Build with scripts/build-builder-appliance.sh on ARM64 Linux, then \
             copy to that path or set VZCTL_BUILDER_IMAGE. Release tag: {BUILDER_RELEASE_TAG}",
            cached.display()
        ),
    ))
}

/// Return a cached appliance, or provision one from `debian-latest` on first use.
pub fn ensure_builder_image(images_dir: &Path, progress: bool) -> Result<PathBuf, Failure> {
    if std::env::var_os("VZCTL_BUILDER_IMAGE").is_some() {
        return resolve_builder_image(images_dir);
    }
    if let Ok(path) = resolve_builder_image(images_dir) {
        return Ok(path);
    }
    provision_builder_image(images_dir, progress)
}

fn provision_builder_image(images_dir: &Path, progress: bool) -> Result<PathBuf, Failure> {
    if progress {
        eprintln!("Provisioning builder appliance from debian-latest (one-time)…");
    }
    let pulled = crate::image::pull("debian-latest", images_dir).map_err(|failure| {
        Failure::new(
            failure.code,
            format!(
                "cannot pull debian-latest for builder appliance: {}",
                failure.message
            ),
        )
    })?;
    let dest = builder_image_path(images_dir);
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent).map_err(io_err)?;
    }
    let tmp = dest.with_extension("provisioning.raw");
    let _ = fs::remove_file(&tmp);
    copy_or_clone(&pulled.image_path, &tmp)?;
    resize_raw(&tmp, "12G")?;
    if progress {
        eprintln!("Installing libguestfs in builder VM…");
    }
    let runbook = bootstrap_runbook();
    boot_builder(&BuilderBoot {
        work: builder_work_dir()?.path(),
        root_disk: &tmp,
        data_disk: None,
        staging_dir: None,
        runbook: &runbook,
        timeout: BOOTSTRAP_TIMEOUT,
        progress,
    })?;
    publish_appliance(&tmp, &dest)?;
    if progress {
        eprintln!("Builder appliance ready.");
    }
    Ok(dest)
}

/// Replaces the cached appliance and drops the digest that described the old one.
fn publish_appliance(provisioned: &Path, destination: &Path) -> Result<(), Failure> {
    match fs::remove_file(destination.with_extension("sha256")) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => return Err(io_err(error)),
        _ => {}
    }
    fs::rename(provisioned, destination).map_err(io_err)
}

fn resize_raw(path: &Path, size: &str) -> Result<(), Failure> {
    let qemu = crate::hostbin::resolve("qemu-img")
        .map_err(|error| Failure::new(EXIT_UNAVAILABLE, error))?;
    let status = Command::new(qemu)
        .args(["resize", "-f", "raw"])
        .arg(path)
        .arg(size)
        // "Image resized." would otherwise end up in our own JSON on stdout.
        .stdout(Stdio::null())
        .status()
        .map_err(|error| {
            Failure::new(
                EXIT_UNAVAILABLE,
                format!("cannot start qemu-img resize: {error}"),
            )
        })?;
    if status.success() {
        Ok(())
    } else {
        Err(Failure::new(
            EXIT_UNAVAILABLE,
            "qemu-img resize failed for builder appliance",
        ))
    }
}

fn verify_cached_sha256(path: &Path) -> Result<(), Failure> {
    let digest_path = path.with_extension("sha256");
    if !digest_path.is_file() {
        return Ok(());
    }
    let expected = fs::read_to_string(&digest_path)
        .map_err(|error| {
            Failure::new(
                EXIT_UNAVAILABLE,
                format!("cannot read {}: {error}", digest_path.display()),
            )
        })?
        .split_whitespace()
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    if expected.len() != 64 || !expected.chars().all(|c| c.is_ascii_hexdigit()) {
        return Ok(());
    }
    let actual = crate::image::sha256_file(path)?;
    if actual != expected {
        return Err(Failure::new(
            EXIT_UNAVAILABLE,
            format!(
                "builder appliance checksum mismatch for {}: expected {expected}, got {actual}",
                path.display()
            ),
        ));
    }
    Ok(())
}

pub struct BuilderRunOptions<'a> {
    pub appliance: &'a Path,
    pub target_raw: &'a Path,
    pub runbook: &'a Runbook,
    pub staging_dir: Option<&'a Path>,
    pub timeout: Duration,
    pub progress: bool,
}

/// Boots the appliance once with `target_raw` as data disk and runs the runbook.
///
/// The target is replaced only after the runbook succeeded.
pub fn run_builder_vm(options: BuilderRunOptions<'_>) -> Result<(), Failure> {
    if options.progress {
        eprintln!("Starting builder VM…");
    }
    let work = builder_work_dir()?;
    let root_disk = work.path().join("disk.raw");
    let data_disk = work.path().join("dataDisk.raw");
    copy_or_clone(options.appliance, &root_disk)?;
    copy_or_clone(options.target_raw, &data_disk)?;
    boot_builder(&BuilderBoot {
        work: work.path(),
        root_disk: &root_disk,
        data_disk: Some(&data_disk),
        staging_dir: options.staging_dir,
        runbook: options.runbook,
        timeout: options.timeout,
        progress: options.progress,
    })?;
    fs::rename(&data_disk, options.target_raw)
        .or_else(|_| fs::copy(&data_disk, options.target_raw).map(|_| ()))
        .map_err(io_err)
}

/// One builder VM run inside a private work directory.
struct BuilderBoot<'a> {
    work: &'a Path,
    root_disk: &'a Path,
    /// Without a data disk the VM gets DHCP to provision the appliance itself.
    data_disk: Option<&'a Path>,
    staging_dir: Option<&'a Path>,
    runbook: &'a Runbook,
    timeout: Duration,
    progress: bool,
}

/// Creates the private work directory, removed again on drop.
///
/// Kept directly under /tmp: macOS limits AF_UNIX paths to ~104 bytes, and the
/// helper nests `{state}/helpers/{FNV64(vm_id)}.console.sock`.
fn builder_work_dir() -> Result<tempfile::TempDir, Failure> {
    tempfile::Builder::new()
        .prefix("vzb-")
        .tempdir_in("/tmp")
        .map_err(io_err)
}

fn boot_builder(boot: &BuilderBoot<'_>) -> Result<(), Failure> {
    let bundle = boot.work.join("bundle");
    let state = boot.work.join("state");
    let seed = boot.work.join("seed");
    for directory in [&bundle, &state, &seed] {
        fs::create_dir(directory).map_err(io_err)?;
    }
    let vm_id = boot
        .work
        .file_name()
        .unwrap_or_default()
        .to_string_lossy()
        .into_owned();
    write_seed(&seed, &vm_id, boot)?;
    let cidata = bundle.join("cidata.iso");
    create_cidata_iso(&seed, &cidata)?;

    let helper = crate::hostbin::resolve("vz-helper")
        .map_err(|error| Failure::new(EXIT_UNAVAILABLE, error))?;
    let logs = helper_logs_dir();
    let stderr_path = boot.work.join("helper.stderr");
    let mut command = Command::new(helper);
    command
        .args(["run", "--vm-id", &vm_id, "--cpus", "2"])
        .args(["--memory-mib", "2048", "--bundle"])
        .arg(&bundle)
        .arg("--disk")
        .arg(boot.root_disk)
        .arg("--cidata")
        .arg(&cidata)
        .arg("--supervisor-sock")
        .arg(state.join("missing.sock"));
    if let Some(data_disk) = boot.data_disk {
        command.arg("--data-disk").arg(data_disk);
    }
    let mut child = command
        .env("VZCTL_STATE_DIR", &state)
        .env("VZCTL_LOGS_DIR", &logs)
        .stdout(Stdio::null())
        .stderr(File::create(&stderr_path).map_err(io_err)?)
        .spawn()
        .map_err(|error| {
            Failure::new(EXIT_UNAVAILABLE, format!("cannot start vz-helper: {error}"))
        })?;
    let outcome = wait_for_result(&mut child, &logs, &vm_id, &stderr_path, boot);
    let _ = child.kill();
    let _ = child.wait();

    let result = outcome?;
    if result.ok {
        return Ok(());
    }
    Err(Failure::new(
        result.exit,
        result.message.unwrap_or_else(|| {
            format!(
                "builder {} failed in phase {}",
                boot.runbook.op,
                result.phase.as_deref().unwrap_or("unknown")
            )
        }),
    ))
}

/// Polls the serial log until the result marker, the helper exit or the timeout.
fn wait_for_result(
    child: &mut Child,
    logs: &Path,
    vm_id: &str,
    stderr_path: &Path,
    boot: &BuilderBoot<'_>,
) -> Result<BuilderResult, Failure> {
    let started = Instant::now();
    let mut serial_offset = 0;
    loop {
        let exited = child.try_wait().map_err(|error| {
            Failure::new(
                EXIT_IMAGE_CUSTOMIZE,
                format!("cannot wait for builder helper: {error}"),
            )
        })?;
        let serial = find_serial_log(logs, vm_id);
        if let Some(path) = &serial {
            if boot.progress {
                emit_builder_serial_progress(path, &mut serial_offset);
            }
            if let Some(result) = find_builder_result(path) {
                return Ok(result);
            }
        }
        if let Some(status) = exited {
            let mut message =
                format!("builder helper exited ({status}) without VZCTL_BUILDER_RESULT marker");
            if let Some(path) = &serial {
                message.push_str(&format!(" serial={}", path.display()));
            }
            let stderr = fs::read(stderr_path).unwrap_or_default();
            let stderr = String::from_utf8_lossy(&stderr);
            if !stderr.trim().is_empty() {
                message.push_str(&format!(": {}", stderr.trim()));
            }
            return Err(Failure::new(EXIT_IMAGE_CUSTOMIZE, message));
        }
        if started.elapsed() > boot.timeout {
            return Err(Failure::new(
                EXIT_IMAGE_CUSTOMIZE,
                format!(
                    "builder timed out after {}s waiting for result marker",
                    boot.timeout.as_secs()
                ),
            ));
        }
        thread::sleep(Duration::from_millis(500));
    }
}

/// Whether a serial line should be mirrored to stderr when progress is on.
fn should_emit_builder_serial_line(line: &str) -> bool {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return false;
    }
    if trimmed.contains("VZCTL_BUILDER_RESULT") {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.starts_with('[') && lower.contains(']') {
        // Kernel printk timestamps: `[    0.123456] ...`
        return false;
    }
    lower.contains("cloud-init")
        || lower.contains("virt-")
        || lower.contains("guestfs")
        || lower.contains("vzctl")
        || lower.contains("error")
        || lower.contains("fail")
        || lower.contains("apt")
        || lower.contains("unpacking")
        || lower.contains("setting up")
        || lower.starts_with("target root")
}

/// Read newly completed lines from `path` starting at `offset` (byte position).
/// Incomplete trailing fragments are left unread for the next poll, and a
/// truncated log is read again from the start.
fn read_new_serial_lines(path: &Path, offset: &mut u64) -> Vec<String> {
    let mut read = || -> io::Result<Vec<u8>> {
        let mut file = File::open(path)?;
        if *offset > file.metadata()?.len() {
            *offset = 0;
        }
        file.seek(SeekFrom::Start(*offset))?;
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes)?;
        Ok(bytes)
    };
    let bytes = read().unwrap_or_default();
    let complete = bytes
        .iter()
        .rposition(|byte| *byte == b'\n')
        .map_or(0, |end| end + 1);
    *offset += complete as u64;
    String::from_utf8_lossy(&bytes[..complete])
        .lines()
        .map(str::to_string)
        .collect()
}

fn emit_builder_serial_progress(path: &Path, offset: &mut u64) {
    for line in read_new_serial_lines(path, offset) {
        if should_emit_builder_serial_line(&line) {
            eprintln!("builder: {line}");
        }
    }
}

/// Finds `{vm_id}-{hash}.serial.log`, the name chosen by `vz-helper`.
fn find_serial_log(logs: &Path, vm_id: &str) -> Option<PathBuf> {
    let prefix = format!("{vm_id}-");
    fs::read_dir(logs)
        .ok()?
        .flatten()
        .find(|entry| {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            name.starts_with(&prefix) && name.ends_with(".serial.log")
        })
        .map(|entry| entry.path())
}

/// Log directory of `vz-helper`: `VZCTL_LOGS_DIR` or `~/Library/Logs/vzctl`.
fn helper_logs_dir() -> PathBuf {
    std::env::var_os("VZCTL_LOGS_DIR")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(std::env::var_os("HOME").unwrap_or_else(|| "/tmp".into()))
                .join("Library/Logs/vzctl")
        })
}

/// Writes the NoCloud seed that carries the staging files and the runbook.
fn write_seed(seed: &Path, vm_id: &str, boot: &BuilderBoot<'_>) -> Result<(), Failure> {
    let mut write_files = Vec::new();
    if let Some(staging) = boot.staging_dir {
        for (name, mode) in crate::guest_utils::AGENT_PAYLOAD_FILES {
            let path = staging.join(name);
            if *name == "iwatch" && !path.is_file() {
                continue;
            }
            let bytes = fs::read(&path).map_err(|error| {
                Failure::new(
                    EXIT_UNAVAILABLE,
                    format!("missing bake staging file {}: {error}", path.display()),
                )
            })?;
            write_files.push(json!({
                "path": format!("{BUILDER_STAGING_DIR}/{name}"),
                "permissions": mode,
                "encoding": "b64",
                "content": STANDARD.encode(bytes),
            }));
        }
    }
    let user_data = json!({"write_files": write_files, "runcmd": [boot.runbook.script]});
    let network = if boot.data_disk.is_none() {
        "version: 2\nethernets:\n  id0:\n    dhcp4: true\n    optional: true\n"
    } else {
        "version: 2\n"
    };
    for (name, content) in [
        (
            "meta-data",
            format!("instance-id: {vm_id}\nlocal-hostname: vzctl-builder\n"),
        ),
        ("user-data", format!("#cloud-config\n{user_data}\n")),
        ("network-config", network.to_string()),
    ] {
        fs::write(seed.join(name), content).map_err(io_err)?;
    }
    Ok(())
}

fn create_cidata_iso(seed: &Path, destination: &Path) -> Result<(), Failure> {
    let output = Command::new("hdiutil")
        .args([
            "makehybrid",
            "-iso",
            "-joliet",
            "-default-volume-name",
            "cidata",
            "-o",
        ])
        .arg(destination)
        .arg(seed)
        .output()
        .map_err(|error| {
            Failure::new(EXIT_UNAVAILABLE, format!("cannot start hdiutil: {error}"))
        })?;
    if output.status.success() {
        Ok(())
    } else {
        Err(Failure::new(
            EXIT_UNAVAILABLE,
            format!(
                "hdiutil failed: {}",
                String::from_utf8_lossy(&output.stderr).trim()
            ),
        ))
    }
}

/// Writable private copy. Image objects are read-only and both clonefile and
/// `fs::copy` carry that mode over, but the caller resizes or boots the copy.
fn copy_or_clone(source: &Path, destination: &Path) -> Result<(), Failure> {
    crate::vm_create::clonefile_path(source, destination)
        .or_else(|_| fs::copy(source, destination).map(|_| ()))
        .and_then(|()| fs::set_permissions(destination, fs::Permissions::from_mode(0o600)))
        .map_err(io_err)
}

fn io_err(error: io::Error) -> Failure {
    Failure::new(EXIT_UNAVAILABLE, error.to_string())
}

/// `image.backend` doctor check: which backend can bake and seal offline.
pub(crate) fn doctor_builder_check(images_dir: &Path) -> Check {
    let local_ok = local_backend_available();
    let cached = builder_image_path(images_dir);
    let cache_ok = cached.is_file() && verify_cached_sha256(&cached).is_ok();
    let env_set = std::env::var_os("VZCTL_BUILDER_IMAGE").is_some();
    let (status, message) = if local_ok {
        (
            CheckStatus::Ok,
            "local virt-customize/qemu-img available for image seal/bake".to_string(),
        )
    } else if cache_ok || env_set {
        (
            CheckStatus::Ok,
            "builder appliance available for image seal/bake".to_string(),
        )
    } else {
        (
            CheckStatus::Warn,
            format!(
                "no image customization backend: install virt-customize or cache appliance at {}",
                cached.display()
            ),
        )
    };
    let details = json!({
        "local_virt_customize": local_ok,
        "appliance_cached": cache_ok,
        "appliance_path": cached,
        "VZCTL_BUILDER_IMAGE": env_set,
        "backend": select_backend_kind().ok().map(|kind| match kind {
            ImageBackendKind::Local => "local",
            ImageBackendKind::Builder => "builder",
        }),
    });
    Check::new("image.backend", status, message, details)
}

pub fn default_timeout() -> Duration {
    std::env::var("VZCTL_BUILDER_TIMEOUT_SECS")
        .ok()
        .and_then(|value| value.parse().ok())
        .map(Duration::from_secs)
        .unwrap_or_else(|| Duration::from_secs(DEFAULT_TIMEOUT_SECS))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builder_copy_of_a_read_only_image_is_writable() {
        let dir = std::env::temp_dir().join(format!("vzctl-builder-copy-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let (source, copy) = (dir.join("object.raw"), dir.join("copy.raw"));
        fs::write(&source, b"image").unwrap();
        fs::set_permissions(&source, fs::Permissions::from_mode(0o444)).unwrap();

        copy_or_clone(&source, &copy).unwrap();

        assert_eq!(fs::read(&copy).unwrap(), b"image");
        File::options().write(true).open(&copy).unwrap();
        let mode = fs::metadata(&source).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o444);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn filters_empty_and_result_marker_serial_lines() {
        assert!(!should_emit_builder_serial_line(""));
        assert!(!should_emit_builder_serial_line("   "));
        assert!(!should_emit_builder_serial_line(
            "VZCTL_BUILDER_RESULT {\"ok\":true,\"phase\":\"done\",\"exit\":0,\"op\":\"bake\"}"
        ));
        assert!(!should_emit_builder_serial_line(
            "vzctl-builder login: VZCTL_BUILDER_RESULT {\"ok\":false,\"phase\":\"bake\",\"exit\":13}"
        ));
        assert!(should_emit_builder_serial_line("target root /dev/vdb1"));
        assert!(should_emit_builder_serial_line(
            "cloud-init: running modules"
        ));
        assert!(!should_emit_builder_serial_line(
            "[    0.012345] Linux version 6.1.0"
        ));
        assert!(should_emit_builder_serial_line(
            "Setting up qemu-utils (1:8.2)"
        ));
    }

    #[test]
    fn serial_offset_reader_returns_only_new_complete_lines() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("serial.log");

        fs::write(&path, "line-one\nline-two\nincompl").unwrap();
        let mut offset = 0u64;
        let first = read_new_serial_lines(&path, &mut offset);
        assert_eq!(first, vec!["line-one", "line-two"]);
        assert_eq!(offset, b"line-one\nline-two\n".len() as u64);

        // Incomplete fragment stays until newline arrives.
        let second = read_new_serial_lines(&path, &mut offset);
        assert!(second.is_empty());

        let mut file = fs::OpenOptions::new().append(true).open(&path).unwrap();
        use std::io::Write;
        write!(file, "ete\nline-three\n").unwrap();
        drop(file);

        let third = read_new_serial_lines(&path, &mut offset);
        assert_eq!(third, vec!["incomplete", "line-three"]);
    }

    #[test]
    fn serial_offset_counts_bytes_of_binary_output() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("serial.log");
        fs::write(&path, b"boot \xff\xff\xff\n").unwrap();
        let mut offset = 0;
        assert_eq!(read_new_serial_lines(&path, &mut offset).len(), 1);
        let mut bytes = fs::read(&path).unwrap();
        bytes.extend(b"target root /dev/vdb1\n");
        fs::write(&path, bytes).unwrap();
        assert_eq!(
            read_new_serial_lines(&path, &mut offset),
            vec!["target root /dev/vdb1"]
        );
    }

    #[test]
    fn a_provisioned_appliance_replaces_the_old_digest() {
        let directory = tempfile::tempdir().unwrap();
        let destination = builder_image_path(directory.path());
        fs::create_dir_all(destination.parent().unwrap()).unwrap();
        fs::write(&destination, b"corrupt").unwrap();
        fs::write(destination.with_extension("sha256"), "a".repeat(64)).unwrap();
        assert!(verify_cached_sha256(&destination).is_err());
        let provisioned = directory.path().join("new.raw");
        fs::write(&provisioned, b"fresh").unwrap();
        publish_appliance(&provisioned, &destination).unwrap();
        assert!(verify_cached_sha256(&destination).is_ok());
        assert_eq!(fs::read(&destination).unwrap(), b"fresh");
    }

    #[test]
    fn seed_carries_the_runbook_and_staging_files() {
        let staging = tempfile::tempdir().unwrap();
        for (name, _) in crate::guest_utils::AGENT_PAYLOAD_FILES {
            if *name != "iwatch" {
                fs::write(staging.path().join(name), name).unwrap();
            }
        }
        let seed = tempfile::tempdir().unwrap();
        let runbook = bake_runbook();
        let boot = BuilderBoot {
            work: seed.path(),
            root_disk: seed.path(),
            data_disk: Some(seed.path()),
            staging_dir: Some(staging.path()),
            runbook: &runbook,
            timeout: Duration::ZERO,
            progress: false,
        };
        write_seed(seed.path(), "vzb-test", &boot).unwrap();
        let text = fs::read_to_string(seed.path().join("user-data")).unwrap();
        assert!(text.starts_with("#cloud-config\n"));
        let user_data: serde_yaml::Value = serde_yaml::from_str(&text).unwrap();
        assert_eq!(user_data["runcmd"][0], runbook.script.as_str());
        let files = user_data["write_files"].as_sequence().unwrap();
        assert_eq!(
            files.len(),
            crate::guest_utils::AGENT_PAYLOAD_FILES.len() - 1
        );
        assert_eq!(files[0]["permissions"], "0755");
        assert_eq!(files[0]["content"], STANDARD.encode("vzctl-agent").as_str());
    }
}
