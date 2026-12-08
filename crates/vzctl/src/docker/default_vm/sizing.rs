//! Autosizing: daily peaks of guest use (`projects/default/docker/sizing.json`)
//! and the size they recommend. Pure; the size is applied while the VM is
//! stopped, before its next start.
use super::settings::{Bounds, Settings, Size, Sizing};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// Days of peaks kept for the recommendation.
const DAYS: usize = 7;
/// Headroom over the observed p95.
const HEADROOM: f64 = 1.25;
/// Memory is sized in steps of this many MiB.
const MEMORY_STEP_MIB: u64 = 512;
/// Above this filesystem fill the disk grows by [`HEADROOM`].
const DISK_GROW_PERCENT: f64 = 75.0;

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Record {
    /// Peak use per UTC day (`YYYY-MM-DD`), the last [`DAYS`] days.
    pub(crate) days: BTreeMap<String, DayPeak>,
    /// An OOM kill happened since the VM last started with an applied size.
    pub(crate) oom_since_start: bool,
    /// Last fill of the filesystem holding Docker's data, percent.
    pub(crate) disk_used_percent: Option<f64>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct DayPeak {
    /// Memory in use without page cache (MemTotal − MemAvailable).
    pub(crate) memory_mib: u64,
    /// Busy CPU cores.
    pub(crate) cores: f64,
}

/// One observation of the running guest.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(super) struct Sample {
    pub(super) memory_mib: u64,
    /// Memory the guest has; the peak of a day with an OOM kill.
    pub(super) memory_total_mib: u64,
    pub(super) cores: f64,
    pub(super) disk_used_percent: f64,
    /// `oom_kill` from `/proc/vmstat`: kills since the guest booted.
    pub(super) oom_kills: u64,
}

/// Folds `sample` into the peak of `day` and forgets days beyond [`DAYS`].
/// A guest that killed for memory since boot counts as full: the spike was
/// cut off before any sample saw it, and the peak keeps memory from
/// shrinking back into the next OOM for a week.
pub(super) fn record(record: &mut Record, sample: &Sample, day: &str) {
    let memory_mib = if sample.oom_kills > 0 {
        sample.memory_mib.max(sample.memory_total_mib)
    } else {
        sample.memory_mib
    };
    let peak = record.days.entry(day.to_string()).or_default();
    peak.memory_mib = peak.memory_mib.max(memory_mib);
    peak.cores = peak.cores.max(sample.cores);
    while record.days.len() > DAYS {
        record.days.pop_first();
    }
    record.oom_since_start |= sample.oom_kills > 0;
    record.disk_used_percent = Some(sample.disk_used_percent);
}

/// A recommended size and why it differs from the active one.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Learned {
    pub(crate) size: Size,
    pub(crate) reasons: Vec<String>,
}

/// Fixed settings win; `auto` resources follow p95 of the daily peaks with
/// headroom inside the autosize bounds. An OOM kill raises memory a step
/// over the active size; the disk only grows, when it is filling up.
pub(crate) fn recommend(settings: &Settings, active: Size, record: &Record) -> Learned {
    let mut reasons = Vec::new();
    let cpus = match settings.cpus {
        Sizing::Fixed(cpus) => cpus,
        Sizing::Auto => {
            let observed = p95(record, |peak| peak.cores);
            if let Some(cores) = observed {
                reasons.push(format!("cpus: p95 {cores:.1} busy cores × {HEADROOM}"));
            }
            let learned = observed.map(|cores| (cores * HEADROOM).ceil() as u32);
            clamp(learned.unwrap_or(active.cpus), settings.autosize.cpus)
        }
    };
    let memory_mib = match settings.memory_mib {
        Sizing::Fixed(mib) => mib,
        Sizing::Auto => {
            let observed = p95(record, |peak| peak.memory_mib as f64);
            if let Some(mib) = observed {
                reasons.push(format!("memory: p95 {mib:.0}MiB in use × {HEADROOM}"));
            }
            let mut learned = observed
                .map(|mib| memory_step(mib * HEADROOM))
                .unwrap_or(active.memory_mib);
            if record.oom_since_start {
                learned = learned.max(memory_step(active.memory_mib as f64 * HEADROOM));
                reasons.push("memory: OOM kill since start".to_string());
            }
            clamp(learned, settings.autosize.memory_mib)
        }
    };
    let disk_gib = match settings.disk_gib {
        Sizing::Fixed(gib) => gib,
        Sizing::Auto => match record.disk_used_percent {
            Some(used) if used > DISK_GROW_PERCENT => {
                reasons.push(format!("disk: {used:.0}% full"));
                clamp(
                    (active.disk_gib as f64 * HEADROOM).ceil() as u64,
                    settings.autosize.disk_gib,
                )
            }
            _ => active.disk_gib,
        },
    };
    if record.days.is_empty() {
        reasons.push("no samples yet".to_string());
    }
    Learned {
        // A disk never shrinks: its blocks would be cut off.
        size: Size {
            cpus,
            memory_mib,
            disk_gib: disk_gib.max(active.disk_gib),
        },
        reasons,
    }
}

/// Nearest-rank p95 of a daily peak; `None` without samples.
fn p95(record: &Record, value: impl Fn(&DayPeak) -> f64) -> Option<f64> {
    let mut values = record.days.values().map(value).collect::<Vec<_>>();
    values.sort_by(f64::total_cmp);
    let rank = (values.len() as f64 * 0.95).ceil() as usize;
    values.get(rank.checked_sub(1)?).copied()
}

/// Rounds up to whole [`MEMORY_STEP_MIB`] steps.
fn memory_step(mib: f64) -> u64 {
    (mib / MEMORY_STEP_MIB as f64).ceil() as u64 * MEMORY_STEP_MIB
}

fn clamp<T: Ord + Copy>(value: T, bounds: Bounds<T>) -> T {
    value.clamp(bounds.min, bounds.max)
}
