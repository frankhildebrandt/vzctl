//! The real [`Host`]: supervisor RPC, `vm create` and the Docker context.
use super::lifecycle::{presence_from, Host, Presence};
use super::settings::{Settings, Size};
use super::shares;
use super::{autosize, load_settings, memory};
use super::{PROJECT, VM};
use crate::docker::context::{ensure_context, ssh_command};
use crate::docker::exec::docker_output;
use crate::exit::EXIT_OPERATION;
use crate::failure::Failure;
use serde_json::json;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const POLL_INTERVAL: Duration = Duration::from_secs(2);

pub(super) struct SupervisorHost {
    state_dir: PathBuf,
}

impl SupervisorHost {
    pub(super) fn new(state_dir: &Path) -> Self {
        Self {
            state_dir: state_dir.to_path_buf(),
        }
    }

    fn socket(&self) -> PathBuf {
        self.state_dir.join("vz.sock")
    }

    fn rpc(&self, method: &str, params: serde_json::Value) -> Result<serde_json::Value, Failure> {
        crate::vm::supervisor_rpc_deadline(&self.socket(), method, params, 5)
            .map_err(|(code, message)| Failure::new(code, message))
    }

    fn agent_ready(&self) -> bool {
        self.rpc("vm.agent.health", json!({ "vm_id": vm_id() }))
            .is_ok_and(|health| matches!(health["status"].as_str(), Some("ok" | "degraded")))
    }

    fn docker_ready(&self, context: &str) -> bool {
        let args = ["info", "--format", "{{.ServerVersion}}"].map(String::from);
        let ssh = ssh_command(&self.state_dir, PROJECT);
        docker_output(context, &ssh, &args).is_ok_and(|(code, _, _)| code == 0)
    }

    /// Without the reserve the VM keeps its present memory.
    fn reserve_memory(&self) {
        let installed = load_settings(&self.state_dir)
            .and_then(|settings| memory::install(&self.state_dir, &settings));
        let reserves = installed.is_ok();
        let remembered = autosize::remember(&self.state_dir, |record| {
            record.reserves_memory = reserves;
            record.memory_open_mib = None;
        });
        if let Err(failure) = installed.and(remembered) {
            progress(&format!(
                "warning: memory does not grow: {}",
                failure.message
            ));
        }
    }

    /// Stops the VM gracefully and waits until it is down.
    pub(super) fn stop(&self) -> Result<(), Failure> {
        crate::vm::stop_vm(&vm_id(), true, &self.socket()).map(drop)
    }

    /// `vms/default/docker/vm.json` once the VM has been created.
    pub(super) fn manifest(&self) -> Option<serde_json::Value> {
        let bytes = std::fs::read(manifest_path(&self.state_dir)).ok()?;
        serde_json::from_slice(&bytes).ok()
    }
}

impl Host for SupervisorHost {
    fn presence(&self) -> Result<Presence, Failure> {
        let inventory = self.rpc("vm.list", json!({}))?;
        let exists = manifest_path(&self.state_dir).is_file();
        Ok(presence_from(exists, &inventory))
    }

    fn create(&self, image: &str, size: Size) -> Result<(), Failure> {
        progress(&format!(
            "creating {} from {image} ({} vCPU, {}MiB, {}G)",
            vm_id(),
            size.cpus,
            size.memory_mib,
            size.disk_gib
        ));
        let args = [
            VM,
            "--from",
            image,
            "--disk",
            &size.disk_gib.to_string(),
            "--cpus",
            &size.cpus.to_string(),
            "--memory",
            &format!("{}MiB", size.memory_mib),
            "--role",
            "docker",
            "--project",
            PROJECT,
            "--format",
            "json",
        ]
        .map(String::from);
        let options = crate::vm_create::parse_vm_create_options(args.into_iter())?;
        crate::vm_create::create_vm(options).map(drop)
    }

    fn start(&self) -> Result<(), Failure> {
        shares::configure(&self.state_dir)?;
        progress(&format!("starting {}", vm_id()));
        crate::vm::start_vm(&vm_id(), &self.socket()).map(drop)
    }

    fn wait_ready(&self, timeout: Duration) -> Result<(), Failure> {
        let deadline = Instant::now() + timeout;
        progress("waiting for the guest agent");
        poll(deadline, "the guest agent", || {
            self.agent_ready().then_some(())
        })?;
        if let Err(failure) = shares::attach(&self.state_dir) {
            progress(&format!("warning: folders not shared: {}", failure.message));
        }
        progress("waiting for Docker");
        let context = poll(deadline, "the Docker context", || {
            ensure_context(PROJECT, &self.state_dir, None).ok()
        })?;
        poll(deadline, "Docker", || {
            self.docker_ready(&context).then_some(())
        })?;
        self.reserve_memory();
        progress(&format!("{} is ready", vm_id()));
        Ok(())
    }

    fn resize_target(&self, settings: &Settings) -> Option<Size> {
        let active = autosize::active(&self.manifest()?)?;
        let next = autosize::next(settings, active, &autosize::load(&self.state_dir));
        Some(next.size).filter(|size| *size != active)
    }

    fn resize(&self, target: Size) -> Result<(), Failure> {
        let active = self
            .manifest()
            .and_then(|manifest| autosize::active(&manifest))
            .ok_or_else(|| {
                Failure::new(EXIT_OPERATION, format!("{} has no readable size", vm_id()))
            })?;
        autosize::apply(&self.state_dir, active, target)
    }

    fn wait_stopped(&self, timeout: Duration) -> Result<(), Failure> {
        progress(&format!("waiting for {} to stop", vm_id()));
        let deadline = Instant::now() + timeout;
        poll(deadline, "the VM to stop", || {
            matches!(self.presence(), Ok(Presence::Stopped | Presence::Missing)).then_some(())
        })
    }
}

pub(super) fn vm_id() -> String {
    format!("{PROJECT}/{VM}")
}

fn manifest_path(state_dir: &Path) -> PathBuf {
    state_dir.join("vms").join(PROJECT).join(VM).join("vm.json")
}

/// Progress goes to stderr, so JSON on stdout stays clean.
fn progress(message: &str) {
    eprintln!("default Docker VM: {message}");
}

/// Retries `probe` every [`POLL_INTERVAL`] until it yields or `deadline` passes.
fn poll<T>(
    deadline: Instant,
    what: &str,
    mut probe: impl FnMut() -> Option<T>,
) -> Result<T, Failure> {
    loop {
        if let Some(value) = probe() {
            return Ok(value);
        }
        if Instant::now() >= deadline {
            return Err(Failure::new(
                EXIT_OPERATION,
                format!("timed out waiting for {what} on {}", vm_id()),
            ));
        }
        std::thread::sleep(POLL_INTERVAL);
    }
}
