//! Folders of the Mac inside the default Docker VM, at the same path, so
//! `docker run -v "$PWD":/app` finds them. A change applies at the next start.
use super::host::vm_id;
use super::{guest, load_settings, PROJECT, VM};
use crate::exit::EXIT_OPERATION;
use crate::failure::Failure;
use crate::mounts::{read_manifest_mounts, write_manifest_mounts, ResolvedMount};
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};

/// Marks the mounts owned by the `shares` setting; others came from `vm mount`.
const PREFIX: &str = "share-";
/// Paths the guest does not use itself, so a share never hides its files.
const ROOTS: [&str; 2] = ["/Users/", "/Volumes/"];
const BIND: &str = "/usr/local/lib/vzctl/virtiofs-bind";

/// Installs the drop-in `$1` unless it is current.
const INSTALL_DROP_IN: &str = r#"set -e
file=/etc/systemd/system/docker.service.d/vzctl-shares.conf
[ "$(cat "$file" 2>/dev/null)" != "$1" ] || exit 0
sudo -n mkdir -p "${file%/*}"
printf '%s\n' "$1" | sudo -n tee "$file" >/dev/null
sudo -n systemctl daemon-reload"#;

/// The absolute path of a `shares` entry; `None` when it cannot be shared.
pub(super) fn resolve(entry: &str) -> Option<PathBuf> {
    let path = match entry.strip_prefix('~') {
        Some(rest) => format!("{}{rest}", std::env::var("HOME").ok()?),
        None => entry.to_string(),
    };
    let path = path.trim_end_matches('/');
    let plain = !path.split('/').any(|part| part == ".." || part == ".")
        && !path.contains(|c: char| c.is_control() || matches!(c, '"' | '\\'));
    let shareable = ROOTS
        .iter()
        .any(|root| path.strip_prefix(root).is_some_and(|rest| !rest.is_empty()));
    (plain && shareable).then(|| PathBuf::from(path))
}

/// Writes the configured shares into the manifest of the stopped VM.
pub(super) fn configure(state_dir: &Path) -> Result<(), Failure> {
    let failed = |message| Failure::new(EXIT_OPERATION, message);
    let settings = load_settings(state_dir)?;
    let bundle = bundle(state_dir);
    let current = read_manifest_mounts(&bundle).map_err(failed)?;
    let mut mounts = current.clone();
    mounts.retain(|mount| !mount.name.starts_with(PREFIX));
    mounts.extend(settings.shares.iter().filter_map(|entry| mount(entry)));
    if mounts == current {
        return Ok(());
    }
    write_manifest_mounts(&bundle, &mounts).map_err(failed)
}

/// A folder that is missing now, e.g. on an unplugged disk, is left out.
fn mount(entry: &str) -> Option<ResolvedMount> {
    let source = resolve(entry)?;
    if !source.is_dir() {
        eprintln!(
            "warning: {} does not exist and is not shared",
            source.display()
        );
        return None;
    }
    let target = source.to_string_lossy().into_owned();
    let digest = hex::encode(Sha256::digest(&target));
    Some(ResolvedMount {
        name: format!("{PREFIX}{}", &digest[..8]),
        source,
        target,
        read_only: false,
    })
}

/// Waits until the running guest has its shares, and makes Docker wait for
/// them at the next boot: a container that restarts earlier would see an
/// empty folder.
pub(super) fn attach(state_dir: &Path) -> Result<(), Failure> {
    let mut mounts = read_manifest_mounts(&bundle(state_dir))
        .map_err(|message| Failure::new(EXIT_OPERATION, message))?;
    mounts.retain(|mount| mount.name.starts_with(PREFIX));
    for mount in &mounts {
        let command = ["sudo", "-n", BIND, "mount", &mount.name, &mount.target];
        guest::run(state_dir, &command.map(String::from))?;
    }
    let install = ["sh", "-c", INSTALL_DROP_IN, "sh", &drop_in(&mounts)];
    guest::run(state_dir, &install.map(String::from)).map(drop)
}

/// systemd drop-in for `docker.service`. The leading `-` lets Docker start
/// even when a share was removed since the last boot.
fn drop_in(mounts: &[ResolvedMount]) -> String {
    let mut unit = format!("# managed by vzctl for {}\n[Service]", vm_id());
    for mount in mounts {
        let target = mount.target.replace('%', "%%").replace('$', "$$");
        unit.push_str(&format!(
            "\nExecStartPre=-{BIND} mount {} \"{target}\"",
            mount.name
        ));
    }
    unit
}

fn bundle(state_dir: &Path) -> PathBuf {
    state_dir.join("vms").join(PROJECT).join(VM)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_folders_the_guest_does_not_use_can_be_shared() {
        let home = std::env::var("HOME").unwrap();
        assert_eq!(resolve("/Volumes/Data/"), Some("/Volumes/Data".into()));
        if home.starts_with("/Users/") {
            assert_eq!(resolve("~"), Some(home.clone().into()));
            assert_eq!(resolve("~/src"), Some(format!("{home}/src").into()));
        }
        for entry in [
            "",
            "/",
            "/Users",
            "/Users/",
            "/etc",
            "src",
            "/Users/../etc",
            "/Users/a\"b",
        ] {
            assert_eq!(resolve(entry), None, "{entry:?}");
        }
    }

    #[test]
    fn docker_waits_for_every_share_at_boot() {
        let mount = |name: &str, target: &str| ResolvedMount {
            name: name.into(),
            source: target.into(),
            target: target.into(),
            read_only: false,
        };
        let unit = drop_in(&[
            mount("share-1", "/Users/me"),
            mount("share-2", "/Volumes/100% $x"),
        ]);
        assert_eq!(
            unit.lines().skip(1).collect::<Vec<_>>(),
            [
                "[Service]",
                "ExecStartPre=-/usr/local/lib/vzctl/virtiofs-bind mount share-1 \"/Users/me\"",
                "ExecStartPre=-/usr/local/lib/vzctl/virtiofs-bind mount share-2 \"/Volumes/100%% $$x\"",
            ]
        );
    }

    #[test]
    fn configure_replaces_its_own_mounts_and_keeps_others() {
        let state = tempfile::tempdir().unwrap();
        let bundle = bundle(state.path());
        std::fs::create_dir_all(&bundle).unwrap();
        std::fs::write(
            bundle.join("vm.json"),
            r#"{"mounts":[
                {"name":"mine","source":"/tmp","target":"/srv","read_only":true},
                {"name":"share-old","source":"/Users/gone","target":"/Users/gone"}]}"#,
        )
        .unwrap();
        super::super::store::set(state.path(), "shares", "[]").unwrap();
        configure(state.path()).unwrap();
        let mounts = read_manifest_mounts(&bundle).unwrap();
        assert_eq!(mounts.len(), 1);
        assert_eq!(mounts[0].name, "mine");
    }
}
