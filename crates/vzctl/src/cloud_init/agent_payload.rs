//! First-boot guest-agent install from the NoCloud seed (`cidata.iso`).
//!
//! The agent bundle ships as plain files under `vzctl/` on the seed ISO (not
//! base64 in user-data). A bootcmd mounts the seed read-only and runs the
//! shared `install-agent` script, which is a no-op once the agent exists.

use crate::guest_utils::AGENT_PAYLOAD_FILES;
use crate::*;

/// Seed subdirectory that carries the agent payload.
pub(crate) const PAYLOAD_DIR: &str = "vzctl";

/// Guest marker written last by `install-agent`; skips the mount on later boots.
const INSTALLED_MARKER: &str = "/usr/lib/vzctl-agent/image-metadata.json";

/// Copy a cached guest-utils bundle into `<seed>/vzctl/`. `iwatch` is optional.
pub(crate) fn stage_agent_payload(seed_directory: &Path, bundle_dir: &Path) -> Result<(), Failure> {
    let target = seed_directory.join(PAYLOAD_DIR);
    fs::create_dir(&target).map_err(|error| payload_error(&target, error))?;
    for (name, mode) in AGENT_PAYLOAD_FILES {
        let source = bundle_dir.join(name);
        if *name == "iwatch" && !source.is_file() {
            continue;
        }
        let destination = target.join(name);
        fs::copy(&source, &destination).map_err(|error| payload_error(&source, error))?;
        let mode = u32::from_str_radix(mode, 8).unwrap_or(0o644);
        fs::set_permissions(&destination, fs::Permissions::from_mode(mode))
            .map_err(|error| payload_error(&destination, error))?;
    }
    Ok(())
}

/// Insert the agent install as the first bootcmd entry of `config`.
///
/// bootcmd runs before write_files, so the `vzctl-agent` user exists when the
/// token is written with that owner.
pub(crate) fn prepend_agent_bootcmd(config: &mut serde_yaml::Mapping) {
    let key = serde_yaml::Value::String("bootcmd".into());
    let mut commands = match config.remove(&key) {
        Some(serde_yaml::Value::Sequence(items)) => items,
        _ => Vec::new(),
    };
    commands.insert(0, agent_install_bootcmd());
    config.insert(key, serde_yaml::Value::Sequence(commands));
}

/// bootcmd entry (argv form) that mounts the seed and runs `install-agent`.
pub(crate) fn agent_install_bootcmd() -> serde_yaml::Value {
    serde_yaml::Value::Sequence(
        ["sh", "-c", &agent_install_script()]
            .into_iter()
            .map(|part| serde_yaml::Value::String(part.to_string()))
            .collect(),
    )
}

/// Shell snippet: locate `LABEL=cidata`, mount read-only, install, unmount.
fn agent_install_script() -> String {
    format!(
        "[ -f {INSTALLED_MARKER} ] && exit 0; \
m=/run/vzctl-cidata; mkdir -p \"$m\"; \
dev=$(blkid -L cidata 2>/dev/null || findfs LABEL=cidata 2>/dev/null || findfs LABEL=CIDATA 2>/dev/null || true); \
[ -n \"$dev\" ] || dev=/dev/disk/by-label/cidata; \
mount -t iso9660 -o ro \"$dev\" \"$m\" || {{ echo 'vzctl: cannot mount cidata seed' >&2; exit 1; }}; \
rc=0; sh \"$m/{PAYLOAD_DIR}/install-agent\" --src \"$m/{PAYLOAD_DIR}\" --start || rc=$?; \
umount \"$m\" || true; exit $rc"
    )
}

fn payload_error(path: &Path, error: io::Error) -> Failure {
    Failure::new(
        EXIT_VM_DISK,
        format!("cannot stage agent payload {}: {error}", path.display()),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bootcmd_is_valid_shell_and_skips_installed_agent() {
        let script = agent_install_script();
        let status = Command::new("sh")
            .args(["-n", "-c", &script])
            .status()
            .expect("spawn sh");
        assert!(status.success(), "invalid bootcmd: {script}");
        assert!(script.starts_with("[ -f /usr/lib/vzctl-agent/image-metadata.json ] && exit 0"));
        assert!(script.contains("-o ro"));
        assert!(script.contains("--start"));
    }

    #[test]
    fn agent_bootcmd_runs_before_existing_entries() {
        let mut config = serde_yaml::Mapping::new();
        config.insert(
            serde_yaml::Value::String("bootcmd".into()),
            serde_yaml::to_value(vec![vec!["sh", "-ec", "router"]]).unwrap(),
        );
        prepend_agent_bootcmd(&mut config);
        let commands = config[&serde_yaml::Value::String("bootcmd".into())]
            .as_sequence()
            .unwrap();
        assert_eq!(commands.len(), 2);
        assert_eq!(commands[0], agent_install_bootcmd());
        assert_eq!(commands[1][2], serde_yaml::Value::String("router".into()));
    }

    #[test]
    fn stage_copies_payload_files_with_modes_and_skips_missing_iwatch() {
        let root = std::env::temp_dir().join(format!(
            "vzctl-payload-test-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        ));
        let bundle = root.join("bundle");
        let seed = root.join("seed");
        fs::create_dir_all(&bundle).unwrap();
        fs::create_dir_all(&seed).unwrap();
        for (name, _) in AGENT_PAYLOAD_FILES {
            if *name != "iwatch" {
                fs::write(bundle.join(name), name.as_bytes()).unwrap();
            }
        }
        stage_agent_payload(&seed, &bundle).unwrap();
        let payload = seed.join(PAYLOAD_DIR);
        let mode = |name: &str| {
            fs::metadata(payload.join(name))
                .unwrap()
                .permissions()
                .mode()
                & 0o777
        };
        assert_eq!(mode("vzctl-agent"), 0o755);
        assert_eq!(mode("install-agent"), 0o755);
        assert_eq!(mode("vzctl-agent.service"), 0o644);
        assert!(!payload.join("iwatch").exists());
        fs::remove_dir_all(&root).unwrap();
    }
}
