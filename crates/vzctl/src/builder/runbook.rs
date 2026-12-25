//! Shell runbooks for the builder VM and the result marker they report.

use crate::exit::{EXIT_IMAGE_CUSTOMIZE, EXIT_IMAGE_INVARIANT};
use serde_json::{json, Value};
use std::fs;
use std::path::Path;

pub(super) const BUILDER_RESULT_PREFIX: &str = "VZCTL_BUILDER_RESULT ";
/// Builder-VM directory that receives the agent staging via write_files.
pub(super) const BUILDER_STAGING_DIR: &str = "/var/lib/vzctl-builder/staging";
/// Runs a command inside the mounted target root.
const IN_TARGET: &str = "chroot /mnt/target /bin/sh -c";

#[derive(Debug, Clone)]
pub struct BuilderResult {
    pub ok: bool,
    pub exit: u8,
    pub phase: Option<String>,
    pub message: Option<String>,
}

/// One builder operation as a single shell line for cloud-init `runcmd`.
pub struct Runbook {
    pub op: &'static str,
    pub script: String,
}

impl Runbook {
    /// Runs `steps` until the first failure and reports exactly one outcome first.
    ///
    /// The status is checked after the subshell because `set -e` has no effect
    /// inside a command that is itself followed by `||`.
    fn new(op: &'static str, steps: &[String]) -> Self {
        let body = steps.join("; ");
        let done = report(&json!({"ok": true, "phase": "done", "exit": 0}));
        let failed = abort(op, EXIT_IMAGE_CUSTOMIZE, &format!("{op} failed"));
        Self {
            op,
            script: format!("( set -e; {body}; sync; {done}; poweroff ); [ $? -eq 0 ] || {failed}"),
        }
    }
}

/// Runbook that verifies, cleans and re-verifies the mounted target root.
pub fn seal_runbook() -> Runbook {
    let preserved = |phase| {
        crate::IMAGE_PRESERVATION_CHECKS.iter().map(move |check| {
            let message = format!("preservation failed: {check}");
            target_step(check, phase, EXIT_IMAGE_INVARIANT, &message)
        })
    };
    let mut steps = vec![mount_target()];
    steps.extend(preserved("precheck"));
    steps.extend(crate::IMAGE_CLEANUP_COMMANDS.iter().map(|cleanup| {
        let message = format!("cleanup failed: {cleanup}");
        target_step(cleanup, "customize", EXIT_IMAGE_CUSTOMIZE, &message)
    }));
    steps.extend(preserved("postcheck"));
    steps.extend(crate::IMAGE_CLONE_SAFE_CHECKS.iter().map(|check| {
        target_step(
            check,
            "clone-safe",
            EXIT_IMAGE_INVARIANT,
            "clone-safe failed",
        )
    }));
    steps.push(unmount_target());
    Runbook::new("seal", &steps)
}

/// Runbook that installs the staged agent into the mounted target root.
///
/// Staging files land on cidata via cloud-init write_files; the shared
/// `install-agent` script copies them into `/mnt/target` (offline, via chroot).
/// Nested virt-customize/qemu is avoided because Apple Virtualization does not
/// support nested KVM reliably.
pub fn bake_runbook() -> Runbook {
    let staging = BUILDER_STAGING_DIR;
    Runbook::new(
        "bake",
        &[
            "lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MOUNTPOINTS >/dev/hvc0 || true".into(),
            format!("test -f {staging}/vzctl-agent"),
            format!("test -f {staging}/install-agent"),
            mount_target(),
            format!(
                "sh {staging}/install-agent --src {staging} --root /mnt/target --force >/dev/hvc0 2>&1"
            ),
            unmount_target(),
        ],
    )
}

/// Runbook that turns a stock Debian image into the builder appliance.
pub(super) fn bootstrap_runbook() -> Runbook {
    let steps = [
        "growpart /dev/vda 1 >/dev/hvc0 2>&1 || growpart /dev/sda 1 >/dev/hvc0 2>&1 || true",
        "resize2fs /dev/vda1 >/dev/hvc0 2>&1 || resize2fs /dev/sda1 >/dev/hvc0 2>&1 || true",
        "export DEBIAN_FRONTEND=noninteractive",
        "apt-get update -qq",
        "apt-get install -y -qq libguestfs-tools qemu-utils",
        "command -v virt-customize >/dev/hvc0",
        "command -v qemu-img >/dev/hvc0",
        "printf 'vzctl-builder 1\\n' > /etc/vzctl-builder-release",
        "cloud-init clean --logs --machine-id || true",
        "truncate -s 0 /etc/machine-id",
        "rm -f /var/lib/dbus/machine-id /etc/ssh/ssh_host_* /var/lib/systemd/random-seed",
    ];
    Runbook::new("bootstrap", &steps.map(String::from))
}

/// Finds the first result marker in a serial log.
///
/// Later markers only repeat the outcome of the step that already failed.
pub(super) fn find_builder_result(serial_log: &Path) -> Option<BuilderResult> {
    let log = fs::read(serial_log).ok()?;
    String::from_utf8_lossy(&log)
        .lines()
        .find_map(parse_builder_result_line)
}

/// Parses a marker line; a getty login prompt may precede it on the same line.
fn parse_builder_result_line(line: &str) -> Option<BuilderResult> {
    let (_, payload) = line.split_once(BUILDER_RESULT_PREFIX)?;
    let value: Value = serde_json::from_str(payload.trim()).ok()?;
    let text = |key: &str| value[key].as_str().map(str::to_string);
    Some(BuilderResult {
        ok: value["ok"] == true,
        exit: value["exit"]
            .as_u64()
            .and_then(|exit| u8::try_from(exit).ok())
            .unwrap_or(EXIT_IMAGE_CUSTOMIZE),
        phase: text("phase"),
        message: text("message"),
    })
}

/// Shell command that writes a result marker to the serial console.
fn report(result: &Value) -> String {
    format!(
        "printf '\\n%s\\n' {} > /dev/hvc0",
        quote(&format!("{BUILDER_RESULT_PREFIX}{result}"))
    )
}

/// Shell block that reports a failed phase and powers the builder off.
fn abort(phase: &str, exit: u8, message: &str) -> String {
    let marker = report(&json!({"ok": false, "phase": phase, "exit": exit, "message": message}));
    format!("{{ {marker}; sync; poweroff; exit 1; }}")
}

/// Runs `command` in the target root and aborts with `phase` when it fails.
fn target_step(command: &str, phase: &str, exit: u8, message: &str) -> String {
    let command = quote(command);
    format!("{IN_TARGET} {command} || {}", abort(phase, exit, message))
}

fn quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

/// Resolves the target root partition into `$ROOT`.
///
/// The target image is always the data disk (/dev/vdb). findfs across all disks
/// is no option: the appliance may share labels, and alpine's first partition is
/// a tiny EFI FAT. Alpine labels the root "/", Ubuntu uses cloudimg-rootfs.
fn resolve_target_root() -> String {
    let unresolved = abort(
        "mount",
        EXIT_IMAGE_CUSTOMIZE,
        "cannot resolve target root on /dev/vdb",
    );
    [
        r#"ROOT="""#,
        r#"for part in /dev/vdb[0-9]* /dev/vdbp[0-9]*; do [ -b "$part" ] || continue; label=$(blkid -o value -s LABEL "$part" 2>/dev/null || true); case "$label" in cloudimg-rootfs|ROOT|rootfs|/) ROOT=$part; break ;; esac; done"#,
        r#"if [ -z "$ROOT" ]; then ROOT=$(lsblk -nrbo NAME,SIZE,FSTYPE,TYPE -p /dev/vdb 2>/dev/null | awk '$4=="part" && $3!="" && $3!="vfat" {print $2" "$1}' | sort -n | tail -1 | awk '{print $2}'); fi"#,
        r#"if [ -z "$ROOT" ]; then ROOT=$(lsblk -nrpo NAME,FSTYPE,TYPE /dev/vdb 2>/dev/null | awk '$3=="part" && $2!="" && $2!="vfat" {print $1}' | tail -1); fi"#,
        &format!(r#"if [ -z "$ROOT" ] || [ ! -b "$ROOT" ]; then {unresolved}; fi"#),
        r#"printf 'target root %s\n' "$ROOT" > /dev/hvc0"#,
    ]
    .join("; ")
}

fn mount_target() -> String {
    [
        "mkdir -p /mnt/target",
        &resolve_target_root(),
        r#"mount "$ROOT" /mnt/target"#,
        "mkdir -p /mnt/target/dev /mnt/target/proc /mnt/target/sys",
        "mount --bind /dev /mnt/target/dev",
        "mount -t proc proc /mnt/target/proc",
        "mount -t sysfs sysfs /mnt/target/sys",
    ]
    .join("; ")
}

fn unmount_target() -> String {
    let failed = abort("umount", EXIT_IMAGE_CUSTOMIZE, "umount failed");
    [
        "umount /mnt/target/sys 2>/dev/null || true",
        "umount /mnt/target/proc 2>/dev/null || true",
        "umount /mnt/target/dev 2>/dev/null || true",
        &format!("umount /mnt/target || {failed}"),
    ]
    .join("; ")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    /// Runs a runbook locally with the console redirected to a file.
    fn run_locally(steps: &[&str]) -> BuilderResult {
        let directory = tempfile::tempdir().unwrap();
        let console = directory.path().join("serial.log");
        let steps = steps
            .iter()
            .map(|step| step.to_string())
            .collect::<Vec<_>>();
        let script = Runbook::new("bake", &steps)
            .script
            .replace("> /dev/hvc0", &format!(">> '{}'", console.display()))
            .replace("poweroff", ":")
            .replace("sync", ":");
        Command::new("sh").args(["-c", &script]).status().unwrap();
        find_builder_result(&console).unwrap()
    }

    #[test]
    fn a_failing_step_is_never_reported_as_success() {
        assert!(run_locally(&["true"]).ok);
        let failed = run_locally(&["false", "true"]);
        assert!(!failed.ok);
        assert_eq!(failed.exit, EXIT_IMAGE_CUSTOMIZE);
        assert_eq!(failed.message.as_deref(), Some("bake failed"));
    }

    #[test]
    fn the_failing_phase_wins_over_the_generic_failure() {
        let check = format!(
            "false || {}",
            abort("precheck", EXIT_IMAGE_INVARIANT, "it's missing")
        );
        let failed = run_locally(&[&check, "true"]);
        assert_eq!(failed.exit, EXIT_IMAGE_INVARIANT);
        assert_eq!(failed.phase.as_deref(), Some("precheck"));
        assert_eq!(failed.message.as_deref(), Some("it's missing"));
    }

    #[test]
    fn finds_the_marker_behind_binary_console_output() {
        let directory = tempfile::tempdir().unwrap();
        let log = directory.path().join("serial.log");
        let mut bytes = b"boot \xff\xfe noise\nvzctl-builder login: ".to_vec();
        bytes.extend(b"VZCTL_BUILDER_RESULT {\"ok\":true,\"phase\":\"done\",\"exit\":0}\r\n");
        fs::write(&log, bytes).unwrap();
        let result = find_builder_result(&log).unwrap();
        assert!(result.ok);
        assert_eq!(result.phase.as_deref(), Some("done"));
    }

    #[test]
    fn rejects_malformed_builder_result() {
        assert!(parse_builder_result_line("VZCTL_BUILDER_RESULT not-json").is_none());
        assert!(parse_builder_result_line("other line").is_none());
    }

    #[test]
    fn runbooks_are_single_valid_shell_lines() {
        for runbook in [bake_runbook(), seal_runbook(), bootstrap_runbook()] {
            let status = Command::new("sh")
                .args(["-n", "-c", &runbook.script])
                .status()
                .unwrap();
            assert!(status.success(), "{} failed sh -n", runbook.op);
            assert!(!runbook.script.contains('\n'), "{}", runbook.op);
        }
    }

    #[test]
    fn runbooks_mount_the_data_disk_directly() {
        for runbook in [bake_runbook(), seal_runbook()] {
            assert!(runbook.script.contains(r#"mount "$ROOT" /mnt/target"#));
            assert!(runbook.script.contains("/dev/vdb"));
            assert!(!runbook.script.contains("findfs"));
            assert!(!runbook.script.contains("virt-customize"));
        }
        assert!(bake_runbook().script.contains(
            "install-agent --src /var/lib/vzctl-builder/staging --root /mnt/target --force"
        ));
        assert!(bootstrap_runbook().script.contains("libguestfs-tools"));
    }
}
