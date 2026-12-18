//! `vzctl docker default maintain`: gathers the facts of the running VM,
//! performs the [`maintenance::plan`] and records the run in
//! `projects/default/docker/maintenance.json`.
use super::host::{vm_id, SupervisorHost};
use super::lifecycle::{Host, Presence};
use super::maintenance::{self, Action, Facts, Load};
use super::settings::Settings;
use super::{activity, autosize, guest, state_file};
use crate::exit::EXIT_OPERATION;
use crate::failure::Failure;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use time::OffsetDateTime;

/// RFC 3339 times of the last prune and trim, and the last run's report.
#[derive(Debug, Default, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Record {
    pub(crate) last_prune: Option<String>,
    pub(crate) last_trim: Option<String>,
    pub(crate) last_run: Option<Value>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(super) struct Options {
    /// Prune now, even when `prune.every` has not passed.
    pub(super) force_prune: bool,
    /// Report the plan without changing anything.
    pub(super) dry_run: bool,
}

pub(super) fn path(state_dir: &Path) -> PathBuf {
    state_file::path(state_dir, "maintenance.json")
}

pub(crate) fn load(state_dir: &Path) -> Record {
    state_file::read(&path(state_dir))
}

/// One maintenance run. A stopped, missing or disabled VM is skipped
/// neutrally: maintenance never starts it.
pub(super) fn run(
    state_dir: &Path,
    settings: &Settings,
    options: Options,
) -> Result<Value, Failure> {
    let now = OffsetDateTime::now_utc();
    let at = state_file::timestamp(now).map_err(operation)?;
    let host = SupervisorHost::new(state_dir);
    let skipped = if settings.enabled {
        Some(host.presence()?)
            .filter(|presence| *presence != Presence::Running)
            .map(Presence::as_str)
    } else {
        Some("disabled")
    };
    let mut report = json!({
        "vmId": vm_id(), "at": at, "dryRun": options.dry_run, "skipped": skipped,
        "actions": [], "keptBecause": null,
        "reclaimed": { "dockerBytes": 0, "hostBytes": 0 },
    });
    if skipped.is_none() && activity::busy(state_dir)? {
        report["keptBecause"] = json!("Docker in use");
    } else if skipped.is_none() {
        let stats = guest::stats(state_dir);
        if !options.dry_run {
            learn(&host, state_dir, &stats, now);
        }
        let facts = facts(state_dir, now, &stats)?;
        let mut plan = maintenance::plan(settings, &facts, options.force_prune);
        if !options.dry_run {
            report["reclaimed"] = reclaim(state_dir, settings, &plan.actions)?;
            if plan.actions.contains(&Action::Stop) {
                plan.kept_because = stop_if_idle(&host, state_dir, facts.last_used)?;
                if plan.kept_because.is_some() {
                    plan.actions.retain(|action| *action != Action::Stop);
                }
            }
        }
        report["actions"] = json!(plan.actions.iter().map(|a| a.as_str()).collect::<Vec<_>>());
        report["keptBecause"] = json!(plan.kept_because);
    }
    if !options.dry_run {
        save(state_dir, &report).map_err(operation)?;
    }
    report["message"] = json!(message(&report));
    Ok(report)
}

/// Feeds autosizing; a failed sample only costs learning, so it warns.
fn learn(host: &SupervisorHost, state_dir: &Path, stats: &Value, now: OffsetDateTime) {
    let cpus = host
        .manifest()
        .and_then(|m| autosize::active(&m))
        .map_or(1, |size| size.cpus);
    if let Err(failure) = autosize::sample(state_dir, stats, cpus, now) {
        eprintln!("warning: autosizing sample failed: {}", failure.message);
    }
}

fn facts(state_dir: &Path, now: OffsetDateTime, stats: &Value) -> Result<Facts, Failure> {
    let record = load(state_dir);
    Ok(Facts {
        now,
        last_prune: state_file::parse_timestamp(record.last_prune.as_deref()),
        last_used: activity::last_used(state_dir),
        running_containers: guest::running_containers(state_dir)?,
        load: Load::from_stats(stats),
    })
}

/// A use can start or finish while pruning. Hold the exclusive lock only
/// for the final activity check and the graceful stop.
fn stop_if_idle(
    host: &SupervisorHost,
    state_dir: &Path,
    last_used: Option<OffsetDateTime>,
) -> Result<Option<&'static str>, Failure> {
    let Some(_idle) = activity::try_idle(state_dir)? else {
        return Ok(Some("Docker in use"));
    };
    if activity::last_used(state_dir) != last_used {
        return Ok(Some("used recently"));
    }
    host.stop()?;
    Ok(None)
}

/// Runs prune and trim in order; returns the bytes Docker and the host got back.
/// Host bytes span prune and trim, since online discard frees space during
/// the prune already.
fn reclaim(state_dir: &Path, settings: &Settings, actions: &[Action]) -> Result<Value, Failure> {
    let before = guest::allocated_bytes(state_dir);
    let mut docker_bytes = 0;
    for action in actions {
        match action {
            Action::Prune => {
                for cmd in maintenance::prune_commands(settings) {
                    docker_bytes += maintenance::reclaimed_bytes(&guest::run(state_dir, &cmd)?);
                }
            }
            Action::Trim => {
                guest::run(
                    state_dir,
                    &["sudo", "-n", "fstrim", "-av"].map(String::from),
                )?;
            }
            Action::Stop => {}
        }
    }
    let host_bytes = before.saturating_sub(guest::allocated_bytes(state_dir));
    Ok(json!({ "dockerBytes": docker_bytes, "hostBytes": host_bytes }))
}

/// Stores the report; prune and trim times only when they ran.
fn save(state_dir: &Path, report: &Value) -> Result<(), String> {
    let at = report["at"].as_str().map(String::from);
    let ran = |action: &str| {
        report["actions"]
            .as_array()
            .is_some_and(|a| a.iter().any(|x| x == action))
    };
    let (pruned, trimmed) = (ran("prune"), ran("trim"));
    state_file::update(&path(state_dir), |record: &mut Record| {
        if pruned {
            record.last_prune = at.clone();
        }
        if trimmed {
            record.last_trim = at;
        }
        record.last_run = Some(report.clone());
    })
}

/// One line, e.g. `prune, trim: 1.2 GB from Docker, 0.9 GB on the host; kept running: used recently`.
pub(super) fn message(report: &Value) -> String {
    if let Some(reason) = report["skipped"].as_str() {
        return format!("{} skipped: {reason}", vm_id());
    }
    let actions = report["actions"]
        .as_array()
        .map(|actions| {
            actions
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join(", ")
        })
        .filter(|joined| !joined.is_empty())
        .unwrap_or_else(|| "nothing due".into());
    let planned = if report["dryRun"] == true {
        " (dry run)"
    } else {
        ""
    };
    let reclaimed = &report["reclaimed"];
    let freed = match (
        reclaimed["dockerBytes"].as_u64(),
        reclaimed["hostBytes"].as_u64(),
    ) {
        (Some(docker), Some(host)) if docker + host > 0 => {
            format!(
                ": {} from Docker, {} on the host",
                gigabytes(docker),
                gigabytes(host)
            )
        }
        _ => String::new(),
    };
    let kept = report["keptBecause"]
        .as_str()
        .map(|reason| format!("; kept running: {reason}"))
        .unwrap_or_default();
    format!("{}: {actions}{planned}{freed}{kept}", vm_id())
}

fn gigabytes(bytes: u64) -> String {
    format!("{:.2} GB", bytes as f64 / 1e9)
}

fn operation(message: String) -> Failure {
    Failure::new(EXIT_OPERATION, message)
}
