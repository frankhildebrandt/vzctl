//! Per-step timeouts for `up|apply|down` (#87 F52).
//!
//! Every journal step runs under a deadline (sensible defaults per step,
//! overridable via `VZCTL_STEP_TIMEOUT` / `VZCTL_STEP_TIMEOUT_<STEP>` in
//! seconds, `0` disables). Child `vzctl` invocations are terminated when the
//! deadline passes, and the lease heartbeat stops renewing shortly after, so a
//! hung step can no longer hold the stack lease forever.

use super::*;
use std::process::{Child, ExitStatus};

pub(super) const STEP_TIMEOUT_ENV: &str = "VZCTL_STEP_TIMEOUT";
/// SIGTERM → SIGKILL grace for a timed-out child.
const KILL_GRACE: Duration = Duration::from_secs(5);
/// The heartbeat keeps renewing this long past the deadline so the step can
/// still kill its child and checkpoint the failure under a valid lease.
const HEARTBEAT_GRACE: Duration = Duration::from_secs(60);

#[derive(Clone, Debug)]
pub(super) struct StepDeadline {
    pub(super) step: String,
    pub(super) timeout: Duration,
    pub(super) at: Instant,
}

impl StepDeadline {
    pub(super) fn new(step: &str, timeout: Duration) -> Self {
        Self {
            step: step.to_string(),
            timeout,
            at: Instant::now() + timeout,
        }
    }

    pub(super) fn expired(&self) -> bool {
        Instant::now() >= self.at
    }

    pub(super) fn failure(&self) -> Failure {
        Failure::new(
            EXIT_OPERATION,
            format!(
                "step {} timed out after {}s (override with {}=<seconds>, 0 disables)",
                self.step,
                self.timeout.as_secs(),
                step_env_name(&self.step),
            ),
        )
    }
}

fn step_env_name(step: &str) -> String {
    format!("{STEP_TIMEOUT_ENV}_{}", step.to_ascii_uppercase())
}

/// Default budget per step: image bake/seal and VM provisioning can take long,
/// pure control-plane steps should finish in minutes.
pub(super) fn default_step_timeout(step: &str) -> Duration {
    let minutes = match step {
        "ensure_images" => 120,
        // Dockerfile builds run inside ensure_containers.
        "ensure_vms" | "await_cloud_init" | "ensure_kubernetes" | "ensure_containers" => 45,
        "await_agents" | "ensure_guest_utils" | "ensure_service_claims" | "destroy_managed" => 20,
        _ => 10,
    };
    Duration::from_secs(minutes * 60)
}

/// Effective timeout for `step`; `None` means unbounded (`0`).
pub(super) fn step_timeout(
    step: &str,
    lookup: impl Fn(&str) -> Option<String>,
) -> Option<Duration> {
    let configured = lookup(&step_env_name(step))
        .or_else(|| lookup(STEP_TIMEOUT_ENV))
        .and_then(|value| value.trim().parse::<u64>().ok());
    match configured {
        Some(0) => None,
        Some(seconds) => Some(Duration::from_secs(seconds)),
        None => Some(default_step_timeout(step)),
    }
}

static CURRENT: Mutex<Option<StepDeadline>> = Mutex::new(None);

fn current_slot() -> std::sync::MutexGuard<'static, Option<StepDeadline>> {
    CURRENT
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// The deadline of the step currently executing, if any.
pub(super) fn current() -> Option<StepDeadline> {
    current_slot().clone()
}

/// Installs the deadline for one step; cleared on drop.
pub(super) struct StepDeadlineGuard;

impl StepDeadlineGuard {
    pub(super) fn enter(step: &str) -> Self {
        let timeout = step_timeout(step, |name| std::env::var(name).ok());
        *current_slot() = timeout.map(|timeout| StepDeadline::new(step, timeout));
        Self
    }
}

impl Drop for StepDeadlineGuard {
    fn drop(&mut self) {
        *current_slot() = None;
    }
}

/// `Some(failure)` once the current step is past its deadline plus grace;
/// the heartbeat then stops renewing the lease.
pub(super) fn heartbeat_expired() -> Option<Failure> {
    let deadline = current()?;
    (Instant::now() >= deadline.at + HEARTBEAT_GRACE).then(|| {
        let mut failure = deadline.failure();
        failure.code = EXIT_LEASE_HELD;
        failure.message = format!("{}; lease no longer renewed", failure.message);
        failure
    })
}

/// Wait for `child`, terminating it (SIGTERM, then SIGKILL) at the deadline.
pub(super) fn wait_child(
    child: &mut Child,
    deadline: Option<&StepDeadline>,
) -> Result<ExitStatus, Failure> {
    let mut pause = Duration::from_millis(5);
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return Ok(status),
            Ok(None) => {}
            Err(error) => return Err(Failure::new(EXIT_OPERATION, format!("wait child: {error}"))),
        }
        if let Some(deadline) = deadline.filter(|deadline| deadline.expired()) {
            terminate(child);
            return Err(deadline.failure());
        }
        thread::sleep(pause);
        pause = (pause * 2).min(Duration::from_millis(100));
    }
}

fn terminate(child: &mut Child) {
    if let Ok(pid) = libc::pid_t::try_from(child.id()) {
        // SAFETY: kill(2) takes plain integers; `pid` is our own not-yet-reaped
        // child, so the PID cannot have been recycled for another process.
        unsafe {
            libc::kill(pid, libc::SIGTERM);
        }
    }
    let grace = Instant::now() + KILL_GRACE;
    while Instant::now() < grace {
        if matches!(child.try_wait(), Ok(Some(_))) {
            return;
        }
        thread::sleep(Duration::from_millis(50));
    }
    let _ = child.kill();
    let _ = child.wait();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn step_timeout_defaults_overrides_and_disable() {
        let none = |_: &str| None;
        assert_eq!(
            step_timeout("ensure_images", none),
            Some(Duration::from_secs(120 * 60))
        );
        assert_eq!(
            step_timeout("ensure_dns", none),
            Some(Duration::from_secs(600))
        );
        let global = |name: &str| (name == STEP_TIMEOUT_ENV).then(|| "42".to_string());
        assert_eq!(
            step_timeout("ensure_dns", global),
            Some(Duration::from_secs(42))
        );
        let specific = |name: &str| match name {
            "VZCTL_STEP_TIMEOUT_ENSURE_DNS" => Some("7".to_string()),
            STEP_TIMEOUT_ENV => Some("42".to_string()),
            _ => None,
        };
        assert_eq!(
            step_timeout("ensure_dns", specific),
            Some(Duration::from_secs(7))
        );
        let disabled = |name: &str| (name == STEP_TIMEOUT_ENV).then(|| "0".to_string());
        assert_eq!(step_timeout("ensure_dns", disabled), None);
        let garbage = |name: &str| (name == STEP_TIMEOUT_ENV).then(|| "soon".to_string());
        assert_eq!(
            step_timeout("ensure_dns", garbage),
            Some(Duration::from_secs(600))
        );
    }

    #[test]
    fn heartbeat_stops_renewing_after_deadline_plus_grace() {
        // Only test touching the process-wide slot.
        let mut deadline = StepDeadline::new("ensure_kubernetes", Duration::from_secs(1));
        *current_slot() = Some(deadline.clone());
        assert!(heartbeat_expired().is_none());
        deadline.at = Instant::now() - HEARTBEAT_GRACE - Duration::from_secs(1);
        *current_slot() = Some(deadline);
        let failure = heartbeat_expired().expect("lease renewal must stop");
        assert_eq!(failure.code, EXIT_LEASE_HELD);
        assert!(failure.message.contains("lease no longer renewed"));
        drop(StepDeadlineGuard);
        assert!(current().is_none());
        assert!(heartbeat_expired().is_none());
    }

    #[test]
    fn timed_out_child_is_terminated() {
        let mut child = Command::new("/bin/sleep").arg("30").spawn().unwrap();
        let deadline = StepDeadline::new("ensure_vms", Duration::from_millis(100));
        let started = Instant::now();
        let failure = wait_child(&mut child, Some(&deadline)).unwrap_err();
        assert!(started.elapsed() < Duration::from_secs(10));
        assert_eq!(failure.code, EXIT_OPERATION);
        assert!(failure.message.contains("step ensure_vms timed out"));
        assert!(failure.message.contains("VZCTL_STEP_TIMEOUT_ENSURE_VMS"));
        // Reaped: no zombie left behind.
        assert!(child.try_wait().unwrap().is_some());
    }

    #[test]
    fn child_finishing_before_deadline_reports_status() {
        let mut child = Command::new("/usr/bin/true").spawn().unwrap();
        let deadline = StepDeadline::new("ensure_vms", Duration::from_secs(30));
        assert!(wait_child(&mut child, Some(&deadline)).unwrap().success());
        let mut child = Command::new("/usr/bin/false").spawn().unwrap();
        assert!(!wait_child(&mut child, None).unwrap().success());
    }
}
