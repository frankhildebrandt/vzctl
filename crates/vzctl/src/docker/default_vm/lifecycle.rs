//! What `ensure` and `start` do with the default Docker VM in each state.
//! The decisions are pure; [`Host`] performs them, so tests can fake it.
use super::settings::{Settings, Size};
use crate::exit::{EXIT_OPERATION, EXIT_UNAVAILABLE};
use crate::failure::Failure;
use serde_json::Value;
use std::time::Duration;

/// A new VM installs the Docker engine on first boot.
pub(super) const CREATE_TIMEOUT: Duration = Duration::from_secs(15 * 60);
pub(super) const START_TIMEOUT: Duration = Duration::from_secs(5 * 60);
/// A graceful guest shutdown, e.g. from idle-stop.
pub(super) const STOP_TIMEOUT: Duration = Duration::from_secs(2 * 60);

/// State of `default/docker`; stopped is a normal state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Presence {
    Missing,
    Stopped,
    Starting,
    Running,
    Stopping,
}

impl Presence {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Missing => "missing",
            Self::Stopped => "stopped",
            Self::Starting => "starting",
            Self::Running => "running",
            Self::Stopping => "stopping",
        }
    }
}

/// The bundle tells missing from stopped: `vm.list` only lists VMs whose
/// helper runs (D-B10).
pub(super) fn presence_from(bundle_exists: bool, inventory: &Value) -> Presence {
    let id = format!("{}/{}", super::PROJECT, super::VM);
    let state = inventory
        .as_array()
        .into_iter()
        .flatten()
        .find(|record| record["vm_id"] == id.as_str())
        .and_then(|record| record["state"].as_str());
    match (bundle_exists, state) {
        (false, _) => Presence::Missing,
        (true, Some("running")) => Presence::Running,
        (true, Some("starting")) => Presence::Starting,
        (true, Some("stopping")) => Presence::Stopping,
        (true, _) => Presence::Stopped,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Step {
    Create(Size),
    /// Applies the size of the next start to the stopped VM.
    Resize(Size),
    Start,
    WaitReady(Duration),
    WaitStopped(Duration),
}

impl Step {
    pub(super) fn as_str(self) -> &'static str {
        match self {
            Self::Create(_) => "create",
            Self::Resize(_) => "resize",
            Self::Start => "start",
            Self::WaitReady(_) => "wait",
            Self::WaitStopped(_) => "waitStopped",
        }
    }
}

/// Whether a missing VM is created (`ensure`) or reported (`start`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Missing {
    Create,
    Fail,
}

/// What the host does for the default Docker VM; faked in tests.
pub(super) trait Host {
    fn presence(&self) -> Result<Presence, Failure>;
    fn create(&self, image: &str, size: Size) -> Result<(), Failure>;
    fn start(&self) -> Result<(), Failure>;
    /// Waits until the guest agent answers and `docker info` succeeds.
    fn wait_ready(&self, timeout: Duration) -> Result<(), Failure>;
    /// Waits until a stopping VM is down.
    fn wait_stopped(&self, timeout: Duration) -> Result<(), Failure>;
    /// The size of the next start when it differs from the active one.
    fn resize_target(&self, settings: &Settings) -> Option<Size>;
    fn resize(&self, target: Size) -> Result<(), Failure>;
}

/// The steps that bring the VM from `presence` to running and ready. A
/// running VM needs none, so everyday `vzctl docker` calls stay fast. A
/// stopped VM takes its new size (`resize`) before it starts.
pub(super) fn plan(
    settings: &Settings,
    presence: Presence,
    missing: Missing,
    resize: Option<Size>,
) -> Result<Vec<Step>, Failure> {
    let start = resize
        .map(Step::Resize)
        .into_iter()
        .chain([Step::Start, Step::WaitReady(START_TIMEOUT)]);
    check_enabled(settings)?;
    match (presence, missing) {
        (Presence::Missing, Missing::Create) => Ok(vec![
            Step::Create(settings.start_size()),
            Step::Start,
            Step::WaitReady(CREATE_TIMEOUT),
        ]),
        (Presence::Missing, Missing::Fail) => Err(Failure::new(
            EXIT_OPERATION,
            "the default Docker VM does not exist yet; create it with `vzctl docker default ensure`",
        )),
        (Presence::Stopped, _) => Ok(start.collect()),
        (Presence::Starting, _) => Ok(vec![Step::WaitReady(START_TIMEOUT)]),
        (Presence::Running, _) => Ok(Vec::new()),
        (Presence::Stopping, _) => Ok([Step::WaitStopped(STOP_TIMEOUT)].into_iter().chain(start).collect()),
    }
}

/// `enabled: false` turns the default Docker VM off instead of creating it.
fn check_enabled(settings: &Settings) -> Result<(), Failure> {
    if settings.enabled {
        return Ok(());
    }
    Err(Failure::new(
        EXIT_UNAVAILABLE,
        "the default Docker VM is disabled (enabled: false); enable it with \
         `vzctl docker default config set enabled true` or pass --project",
    ))
}

/// Plans and performs the steps; returns the state found and the steps taken.
/// A disabled VM fails before the supervisor is asked.
pub(super) fn bring_up(
    host: &impl Host,
    settings: &Settings,
    missing: Missing,
) -> Result<(Presence, Vec<Step>), Failure> {
    check_enabled(settings)?;
    let presence = host.presence()?;
    let resize = matches!(presence, Presence::Stopped | Presence::Stopping)
        .then(|| host.resize_target(settings))
        .flatten();
    let steps = plan(settings, presence, missing, resize)?;
    for step in &steps {
        match *step {
            Step::Create(size) => host.create(&settings.image, size)?,
            Step::Resize(size) => host.resize(size)?,
            Step::Start => host.start()?,
            Step::WaitReady(timeout) => host.wait_ready(timeout)?,
            Step::WaitStopped(timeout) => host.wait_stopped(timeout)?,
        }
    }
    Ok((presence, steps))
}
