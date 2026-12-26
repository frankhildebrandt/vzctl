//! A root LaunchDaemon of vzctl in the system domain.
use crate::exit::EXIT_RESOLVER;
use crate::failure::Failure;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::Duration;

const POLL_INTERVAL: Duration = Duration::from_millis(100);
const GONE_TIMEOUT_POLLS: u32 = 100;

pub(crate) struct HelperJob {
    label: &'static str,
    launchctl: PathBuf,
}

impl HelperJob {
    pub(crate) fn system(label: &'static str) -> Self {
        Self {
            label,
            launchctl: PathBuf::from("launchctl"),
        }
    }

    pub(crate) fn is_loaded(&self) -> bool {
        self.command(&["print", &self.target()])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|status| status.success())
    }

    /// Replaces the loaded job, so that launchd reads the new plist and binary.
    pub(crate) fn reload(&self, plist: &Path) -> Result<(), Failure> {
        self.unload()?;
        self.restart(plist)
    }

    /// Restarts the job and loads it first when launchd does not know it.
    pub(crate) fn restart(&self, plist: &Path) -> Result<(), Failure> {
        if !self.is_loaded() {
            self.run(&["bootstrap", "system", &plist.display().to_string()])?;
        }
        self.run(&["kickstart", "-k", &self.target()])
    }

    /// Unloads the job and waits until it is gone: `bootout` returns while the
    /// helper still shuts down, and launchd refuses a `bootstrap` until then.
    pub(crate) fn unload(&self) -> Result<(), Failure> {
        if !self.is_loaded() {
            return Ok(());
        }
        let _ = self.command(&["bootout", &self.target()]).status();
        for _ in 0..GONE_TIMEOUT_POLLS {
            if !self.is_loaded() {
                return Ok(());
            }
            thread::sleep(POLL_INTERVAL);
        }
        Err(Failure::new(
            EXIT_RESOLVER,
            format!(
                "{} still loaded after bootout; run this command with sudo",
                self.label
            ),
        ))
    }

    fn target(&self) -> String {
        format!("system/{}", self.label)
    }

    fn run(&self, args: &[&str]) -> Result<(), Failure> {
        let action = args[0];
        let status = self.command(args).status().map_err(|error| {
            Failure::new(EXIT_RESOLVER, format!("launchctl {action} failed: {error}"))
        })?;
        if status.success() {
            return Ok(());
        }
        Err(Failure::new(
            EXIT_RESOLVER,
            format!("launchctl {action} failed; run this command with sudo"),
        ))
    }

    fn command(&self, args: &[&str]) -> Command {
        let mut command = Command::new(&self.launchctl);
        command.args(args);
        command
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::PermissionsExt;

    /// Stand-in for launchctl: a job stays loaded for two more `print` calls
    /// after `bootout`, and `bootstrap` fails with 5 while it is loaded.
    const FAKE_LAUNCHCTL: &str = r#"#!/bin/sh
cd "$(dirname "$0")" || exit 1
[ "$1" = print ] || echo "$1" >> calls
case "$1" in
  print)
    [ -f loaded ] || exit 113
    [ -f leaving ] || exit 0
    if [ -s leaving ]; then : > leaving; else rm loaded leaving; fi ;;
  bootout) echo pending > leaving ;;
  bootstrap) [ ! -f loaded ] || exit 5; : > loaded ;;
  kickstart) [ -f loaded ] || exit 113 ;;
esac
"#;

    fn fake_job(loaded: bool) -> (tempfile::TempDir, HelperJob) {
        let root = tempfile::tempdir().unwrap();
        let launchctl = root.path().join("launchctl");
        fs::write(&launchctl, FAKE_LAUNCHCTL).unwrap();
        fs::set_permissions(&launchctl, fs::Permissions::from_mode(0o755)).unwrap();
        if loaded {
            fs::write(root.path().join("loaded"), "").unwrap();
        }
        (
            root,
            HelperJob {
                label: "com.vzctl.test",
                launchctl,
            },
        )
    }

    fn calls(root: &tempfile::TempDir) -> Vec<String> {
        fs::read_to_string(root.path().join("calls"))
            .unwrap_or_default()
            .lines()
            .map(str::to_owned)
            .collect()
    }

    #[test]
    fn reload_waits_until_the_old_job_is_gone() {
        let (root, job) = fake_job(true);
        job.reload(Path::new("helper.plist")).unwrap();
        assert_eq!(calls(&root), ["bootout", "bootstrap", "kickstart"]);
        assert!(job.is_loaded());
    }

    #[test]
    fn restart_loads_a_missing_job() {
        let (root, job) = fake_job(false);
        job.restart(Path::new("helper.plist")).unwrap();
        assert_eq!(calls(&root), ["bootstrap", "kickstart"]);
    }

    #[test]
    fn restart_keeps_a_loaded_job() {
        let (root, job) = fake_job(true);
        job.restart(Path::new("helper.plist")).unwrap();
        assert_eq!(calls(&root), ["kickstart"]);
    }

    #[test]
    fn unload_skips_a_missing_job() {
        let (root, job) = fake_job(false);
        job.unload().unwrap();
        assert!(calls(&root).is_empty());
    }
}
