//! What one maintenance run of the running default Docker VM does: prune
//! when due, trim after a prune, stop when idle. Pure, so it is tested
//! without a VM; `maintain.rs` performs the plan.
use super::settings::{Settings, Trim};
use std::time::Duration;
use time::OffsetDateTime;

/// Above either value the guest counts as busy.
const BUSY_CPU_PERCENT: f64 = 10.0;
const BUSY_LOAD1: f64 = 0.5;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Action {
    Prune,
    Trim,
    Stop,
}

impl Action {
    pub(super) fn as_str(self) -> &'static str {
        match self {
            Self::Prune => "prune",
            Self::Trim => "trim",
            Self::Stop => "stop",
        }
    }
}

/// Guest load from `vm.agent.stats`; `None` when the agent did not say.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub(super) struct Load {
    pub(super) cpu_percent: Option<f64>,
    pub(super) load1: Option<f64>,
}

impl Load {
    pub(super) fn from_stats(stats: &serde_json::Value) -> Self {
        Self {
            cpu_percent: stats["cpu"]["percent"].as_f64(),
            load1: stats["load1"].as_f64(),
        }
    }
}

/// What the run knows about the running VM.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Facts {
    pub(super) now: OffsetDateTime,
    pub(super) last_prune: Option<OffsetDateTime>,
    pub(super) last_used: Option<OffsetDateTime>,
    pub(super) running_containers: usize,
    pub(super) load: Load,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Plan {
    pub(super) actions: Vec<Action>,
    /// Why the VM stays up; `None` when it is stopped as idle.
    pub(super) kept_because: Option<&'static str>,
}

/// Prune when `prune.every` has passed since the last prune (or never ran),
/// or when forced; trim follows a prune unless `trim: never`; stop last.
pub(super) fn plan(settings: &Settings, facts: &Facts, force_prune: bool) -> Plan {
    let mut actions = Vec::new();
    if force_prune || elapsed(facts.last_prune, facts.now, settings.prune.every) {
        actions.push(Action::Prune);
        if settings.trim == Trim::AfterPrune {
            actions.push(Action::Trim);
        }
    }
    let kept_because = idle_verdict(settings, facts).err();
    if kept_because.is_none() {
        actions.push(Action::Stop);
    }
    Plan {
        actions,
        kept_because,
    }
}

/// `Ok` when the VM may be stopped as idle, else the reason it stays up.
/// Unknown load counts as busy: stopping wrongly costs the user a restart.
fn idle_verdict(settings: &Settings, facts: &Facts) -> Result<(), &'static str> {
    if settings.idle_stop.is_zero() {
        return Err("idleStop is 0");
    }
    if facts.running_containers > 0 {
        return Err("containers are running");
    }
    if !elapsed(facts.last_used, facts.now, settings.idle_stop) {
        return Err("used recently");
    }
    match (facts.load.cpu_percent, facts.load.load1) {
        (_, None) => Err("guest load unknown"),
        (Some(cpu), _) if cpu > BUSY_CPU_PERCENT => Err("CPU busy"),
        (_, Some(load1)) if load1 > BUSY_LOAD1 => Err("CPU busy"),
        _ => Ok(()),
    }
}

/// Whether at least `span` lies between `since` and `now`; never is long ago.
fn elapsed(since: Option<OffsetDateTime>, now: OffsetDateTime, span: Duration) -> bool {
    since.is_none_or(|since| (now - since).whole_seconds() >= span.as_secs() as i64)
}

/// The guest commands of a prune, run as root through the agent. Only
/// stopped containers, dangling images and build cache older than the
/// settings; never volumes (`--volumes`) or all unused images (`-a`).
pub(super) fn prune_commands(settings: &Settings) -> Vec<Vec<String>> {
    let until = |age: Duration| format!("until={}s", age.as_secs());
    [
        vec![
            "container".into(),
            "prune".into(),
            "--force".into(),
            "--filter".into(),
            until(settings.prune.stopped_containers_after),
        ],
        vec!["image".into(), "prune".into(), "--force".into()],
        vec![
            "builder".into(),
            "prune".into(),
            "--force".into(),
            "--filter".into(),
            until(settings.prune.build_cache_after),
        ],
    ]
    .into_iter()
    .map(|args| {
        ["sudo", "-n", "docker"]
            .into_iter()
            .map(String::from)
            .chain(args)
            .collect()
    })
    .collect()
}

/// Bytes from Docker's `Total reclaimed space: 1.2GB` (or builder's
/// `Total: 1.2GB`) line; Docker prints decimal units. `0` when absent.
pub(super) fn reclaimed_bytes(output: &str) -> u64 {
    output
        .lines()
        .filter_map(|line| {
            line.trim()
                .strip_prefix("Total reclaimed space:")
                .or_else(|| line.trim().strip_prefix("Total:"))
        })
        .filter_map(|size| decimal_size(size.trim()))
        .sum()
}

/// `1.234MB` → 1234000; units as Docker's `units.HumanSize`.
fn decimal_size(text: &str) -> Option<u64> {
    let split = text.find(|c: char| !(c.is_ascii_digit() || c == '.'))?;
    let number: f64 = text[..split].parse().ok()?;
    let factor = match &text[split..] {
        "B" => 1e0,
        "kB" | "KB" => 1e3,
        "MB" => 1e6,
        "GB" => 1e9,
        "TB" => 1e12,
        _ => return None,
    };
    Some((number * factor).round() as u64)
}
