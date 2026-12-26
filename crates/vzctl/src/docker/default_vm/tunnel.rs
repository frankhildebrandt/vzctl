//! One SSH connection into the running default Docker VM. It carries the
//! guest's Docker socket and every forwarded port, so a port published only
//! on the guest's loopback is reachable too.
use super::PROJECT;
use crate::docker::context::{ssh_config_path, ssh_hostname};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, Instant};

const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const POLL_INTERVAL: Duration = Duration::from_millis(50);

pub(super) struct Tunnel {
    ssh_config: PathBuf,
    /// OpenSSH control socket; ssh appends 17 characters to it while it
    /// starts, and Unix socket paths end at 104.
    control: PathBuf,
    engine: PathBuf,
    log: PathBuf,
    connection: Mutex<Option<Child>>,
}

impl Tunnel {
    /// Ends a connection that an earlier process left behind.
    pub(super) fn new(state_dir: &Path) -> Result<Self, String> {
        let runtime = state_dir.join("runtime");
        fs::create_dir_all(&runtime)
            .map_err(|error| format!("cannot create {}: {error}", runtime.display()))?;
        let tunnel = Self {
            ssh_config: ssh_config_path(state_dir, PROJECT),
            control: runtime.join("docker.ctl"),
            engine: runtime.join("docker.engine"),
            log: runtime.join("docker-tunnel.log"),
            connection: Mutex::new(None),
        };
        tunnel.control(&["-O", "exit"]);
        Ok(tunnel)
    }

    /// Host end of the guest's Docker socket while connected.
    pub(super) fn engine(&self) -> &Path {
        &self.engine
    }

    /// Connects unless the connection still answers.
    pub(super) fn ensure(&self) -> Result<(), String> {
        let mut connection = self
            .connection
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if connection.is_some() && self.answers() {
            return Ok(());
        }
        self.disconnect(connection.take());
        let mut ssh = self.connect()?;
        let ready = self.wait_until_ready(&mut ssh);
        if ready.is_ok() {
            *connection = Some(ssh);
        } else {
            self.disconnect(Some(ssh));
        }
        ready
    }

    pub(super) fn close(&self) {
        let mut connection = self
            .connection
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        self.disconnect(connection.take());
    }

    /// Listens on the Mac's loopback `port` and connects to `target` in the
    /// guest; `false` when the Mac port cannot be bound.
    pub(super) fn forward(&self, port: u16, target: &str) -> bool {
        self.control(&["-O", "forward", "-L", &forward_spec(port, target)])
    }

    pub(super) fn cancel(&self, port: u16, target: &str) {
        self.control(&["-O", "cancel", "-L", &forward_spec(port, target)]);
    }

    fn answers(&self) -> bool {
        self.control(&["-O", "check"])
    }

    /// Sends a control command to the running connection.
    fn control(&self, args: &[&str]) -> bool {
        self.ssh()
            .args(args)
            .arg(ssh_hostname(PROJECT))
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|status| status.success())
    }

    fn connect(&self) -> Result<Child, String> {
        let engine = format!("{}:/var/run/docker.sock", self.engine.display());
        self.ssh()
            .args(["-M", "-N", "-L", &engine, "-E"])
            .arg(&self.log)
            .args([
                "-oBatchMode=yes",
                "-oConnectTimeout=5",
                "-oExitOnForwardFailure=yes",
                "-oServerAliveInterval=5",
                "-oStreamLocalBindUnlink=yes",
            ])
            .arg(ssh_hostname(PROJECT))
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| format!("cannot run ssh: {error}"))
    }

    fn wait_until_ready(&self, ssh: &mut Child) -> Result<(), String> {
        let deadline = Instant::now() + CONNECT_TIMEOUT;
        while Instant::now() < deadline && matches!(ssh.try_wait(), Ok(None)) {
            if self.control.exists() && self.answers() {
                return Ok(());
            }
            std::thread::sleep(POLL_INTERVAL);
        }
        let log = fs::read_to_string(&self.log).unwrap_or_default();
        let reason = log.lines().last().unwrap_or("no answer");
        Err(format!("cannot connect to {}: {reason}", super::vm_id()))
    }

    fn disconnect(&self, connection: Option<Child>) {
        if let Some(mut ssh) = connection {
            let _ = ssh.kill();
            let _ = ssh.wait();
        }
        for path in [&self.control, &self.engine, &self.log] {
            let _ = fs::remove_file(path);
        }
    }

    fn ssh(&self) -> Command {
        let mut command = Command::new("ssh");
        command
            .arg("-F")
            .arg(&self.ssh_config)
            .arg("-S")
            .arg(&self.control)
            .stdin(Stdio::null())
            .stdout(Stdio::null());
        command
    }
}

fn forward_spec(port: u16, target: &str) -> String {
    format!("127.0.0.1:{port}:{target}:{port}")
}
