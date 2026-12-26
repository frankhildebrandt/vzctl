//! Read a single running Docker VM over SSH without preparing or changing a
//! shared Docker context. Desktop clients can ignore DOCKER_SSH_COMMAND.
use super::context::{project_docker_dir, DOCKER_USER};
use super::transport::management_address;
use std::fs;
use std::path::Path;
use std::process::{Command, ExitCode, Stdio};

// Exact label values avoid the ambiguous comma-separated .Labels field and
// full inspect output, which would include the container's environment.
const ROW: &str = r#"[{{json .ID}},{{json .Names}},{{json (.Label "vzctl.dev/managed")}},{{json (.Label "vzctl.dev/vm")}},{{json (.Label "com.docker.compose.project")}}]"#;
pub(crate) const LOG_INVENTORY: [&str; 5] = ["ps", "--all", "--no-trunc", "--format", ROW];
const NO_KEY: &str = "Docker project SSH key unavailable";
const NO_HOSTS: &str = "Docker project known_hosts unavailable";

/// Pass on only known local diagnostics, never the guest's raw stderr.
pub(crate) fn log_failure(status: std::process::ExitStatus, stderr: &str) -> String {
    match (status.code(), stderr.trim()) {
        (Some(255), _) => "Docker SSH connection failed".into(),
        (Some(code), NO_KEY | NO_HOSTS) if code == i32::from(crate::exit::EXIT_OPERATION) => {
            stderr.trim().into()
        }
        _ => format!("Docker failed ({status})"),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum LogRead {
    Inventory,
    Lines { id: String, tail: u32 },
}

impl LogRead {
    pub(super) fn parse(args: &[String]) -> Result<Self, String> {
        if args == LOG_INVENTORY {
            return Ok(Self::Inventory);
        }
        if let [verb, timestamps, flag, count, id] = args {
            if verb == "logs"
                && timestamps == "--timestamps"
                && flag == "--tail"
                && (12..=64).contains(&id.len())
                && id.bytes().all(|b| b.is_ascii_hexdigit())
            {
                if let Ok(tail @ 1..=1000) = count.parse() {
                    return Ok(Self::Lines {
                        id: id.clone(),
                        tail,
                    });
                }
            }
        }
        Err("--vm only accepts stack log inventory or bounded logs by container ID".into())
    }

    fn remote_command(&self) -> String {
        // SSH passes one command to the login shell. Only a fixed template,
        // a hex container ID and a parsed number may enter it. Pin the guest
        // engine too, independent of its Docker environment or current context.
        let query = match self {
            Self::Inventory => format!("ps --all --no-trunc --format '{ROW}'"),
            Self::Lines { id, tail } => super::manage::log_args(id, *tail).join(" "),
        };
        format!("exec /usr/bin/env -i PATH=/usr/local/bin:/usr/bin:/bin docker --host unix:///var/run/docker.sock {query}")
    }

    pub(super) fn run(&self, state: &Path, project: &str, key: &str) -> Result<ExitCode, String> {
        let address = management_address(project, state, Some(key))?;
        let directory = std::path::absolute(project_docker_dir(state, project))
            .map_err(|_| "Docker project SSH directory unavailable")?;
        if !regular_file(&directory.join("id_ed25519")) {
            return Err(NO_KEY.into());
        }
        if !regular_file(&directory.join("known_hosts")) {
            return Err(NO_HOSTS.into());
        }
        // Quote paths with spaces and reject ssh_config expansion. Setting
        // IdentityFile explicitly also excludes default identities if the
        // project's key disappears between the check above and ssh startup.
        let directory = directory
            .to_str()
            .filter(|path| {
                !path.contains(['"', '\\', '%', '$']) && !path.chars().any(char::is_control)
            })
            .ok_or("unsupported Docker project SSH path")?;
        let status = Command::new("ssh")
            .args([
                "-F",
                "none",
                "-T",
                "-oBatchMode=yes",
                "-oIdentitiesOnly=yes",
                "-oIdentityAgent=none",
                "-oControlPath=none",
                "-oPreferredAuthentications=publickey",
                "-oStrictHostKeyChecking=yes",
                "-oUpdateHostKeys=no",
                "-oConnectTimeout=3",
                "-oLogLevel=ERROR",
            ])
            // Only project pins may authorize this management address.
            .arg(format!(r#"-oUserKnownHostsFile="{directory}/known_hosts""#))
            .arg(format!(
                r#"-oGlobalKnownHostsFile="{directory}/known_hosts""#
            ))
            .arg(format!(r#"-oIdentityFile="{directory}/id_ed25519""#))
            .arg(format!("{DOCKER_USER}@{address}"))
            .arg(self.remote_command())
            .stdin(Stdio::null())
            .status()
            .map_err(|_| "cannot run Docker SSH client")?;
        Ok(ExitCode::from(status.code().unwrap_or(1) as u8))
    }
}

fn regular_file(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|metadata| metadata.is_file() && metadata.len() > 0)
}
