//! `/var/run/docker.sock` for programs that know no other path. macOS empties
//! `/var/run` at boot, so a root LaunchDaemon sets the link again.
use super::serve::socket_path;
use crate::dns::HelperJob;
use crate::exit::{EXIT_INVALID_INPUT, EXIT_OPERATION};
use crate::failure::Failure;
use serde_json::{json, Value};
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::Path;

const LINK: &str = "/var/run/docker.sock";
const LABEL: &str = "com.vzctl.docker-socket";
const PLIST: &str = "/Library/LaunchDaemons/com.vzctl.docker-socket.plist";

/// Links [`LINK`] to the user's socket, now and at every boot.
pub(super) fn install(state_dir: &Path) -> Result<Value, Failure> {
    require_root("install-socket")?;
    check_owner(state_dir)?;
    let target = socket_path(state_dir);
    check_link(Path::new(LINK), &target)?;
    fs::write(PLIST, plist(&target)).map_err(|error| operation("write", PLIST, &error))?;
    HelperJob::system(LABEL).reload(Path::new(PLIST))?;
    Ok(json!({
        "message": format!("{LINK} → {}", target.display()),
        "link": LINK, "target": target, "plist": PLIST,
    }))
}

pub(super) fn uninstall(state_dir: &Path) -> Result<Value, Failure> {
    require_root("uninstall-socket")?;
    let target = socket_path(state_dir);
    HelperJob::system(LABEL).unload()?;
    for path in [PLIST, LINK] {
        let ours = path == PLIST || fs::read_link(LINK).is_ok_and(|link| link == target);
        if ours && Path::new(path).symlink_metadata().is_ok() {
            fs::remove_file(path).map_err(|error| operation("remove", path, &error))?;
        }
    }
    Ok(json!({ "message": format!("{LINK} removed"), "link": LINK }))
}

fn require_root(verb: &str) -> Result<(), Failure> {
    // SAFETY: geteuid takes no arguments, cannot fail and touches no memory.
    if unsafe { libc::geteuid() } == 0 {
        return Ok(());
    }
    Err(Failure::new(
        EXIT_INVALID_INPUT,
        format!("{LINK} belongs to root; run: sudo vzctl docker default {verb}"),
    ))
}

/// `sudo -H` would link root's own, empty state directory.
fn check_owner(state_dir: &Path) -> Result<(), Failure> {
    let owner = fs::metadata(state_dir).map(|metadata| metadata.uid()).ok();
    if owner.is_some_and(|uid| uid != 0) {
        return Ok(());
    }
    Err(Failure::new(
        EXIT_INVALID_INPUT,
        format!(
            "{} is not a user's vzctl state directory; run sudo without -H or set VZCTL_STATE_DIR",
            state_dir.display()
        ),
    ))
}

/// Refuses to replace the socket of another Docker installation.
fn check_link(link: &Path, target: &Path) -> Result<(), Failure> {
    let foreign = match fs::read_link(link) {
        Ok(current) => current != target,
        Err(_) => link.symlink_metadata().is_ok(),
    };
    if !foreign {
        return Ok(());
    }
    Err(Failure::new(
        EXIT_OPERATION,
        format!(
            "{} belongs to another Docker installation; remove it first",
            link.display()
        ),
    ))
}

fn plist(target: &Path) -> String {
    let target = target
        .to_string_lossy()
        .replace('&', "&amp;")
        .replace('<', "&lt;");
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>{LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/ln</string>
        <string>-sfn</string>
        <string>{target}</string>
        <string>{LINK}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
"#
    )
}

fn operation(action: &str, path: &str, error: &std::io::Error) -> Failure {
    Failure::new(EXIT_OPERATION, format!("cannot {action} {path}: {error}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_foreign_docker_socket_is_kept() {
        let root = tempfile::tempdir().unwrap();
        let (link, target) = (root.path().join("link"), root.path().join("docker.sock"));
        assert!(check_link(&link, &target).is_ok());
        std::os::unix::fs::symlink(&target, &link).unwrap();
        assert!(check_link(&link, &target).is_ok());
        assert!(check_link(&link, Path::new("/other/docker.sock")).is_err());
        fs::write(&target, "a real socket").unwrap();
        assert!(check_link(&target, &link).is_err());
    }

    #[test]
    fn the_plist_is_valid_and_keeps_the_path() {
        let file = tempfile::NamedTempFile::new().unwrap();
        fs::write(file.path(), plist(Path::new("/Users/a & b/docker.sock"))).unwrap();
        let output = std::process::Command::new("plutil")
            .args(["-extract", "ProgramArguments.2", "raw", "-o", "-"])
            .arg(file.path())
            .output()
            .unwrap();
        assert_eq!(output.stdout, b"/Users/a & b/docker.sock\n");
    }
}
