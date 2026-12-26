//! The size of the default Docker VM at its next start. CPUs and memory use
//! the most `autosize` and the Mac allow, since unused ones cost next to
//! nothing (see `memory.rs`); the disk grows when it fills up.
use super::settings::{Bounds, Settings, Size, Sizing};
use crate::units::format_mib;
use serde::{Deserialize, Serialize};

/// Above this filesystem fill the disk grows by [`DISK_GROWTH`].
const DISK_GROW_PERCENT: f64 = 75.0;
const DISK_GROWTH: f64 = 1.25;

/// What the running guest told last (`projects/default/docker/sizing.json`).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub(crate) struct Record {
    /// Fill of the filesystem holding Docker's data, percent.
    pub(crate) disk_used_percent: Option<f64>,
    /// Memory the guest opened since it booted; the rest is reserved.
    pub(crate) memory_open_mib: Option<u64>,
    /// The guest reserves surplus memory from its next boot on.
    pub(crate) reserves_memory: bool,
}

/// What this Mac can give to one VM.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Mac {
    pub(crate) cpus: u32,
    pub(crate) memory_mib: u64,
}

/// The size of the next start and why it differs from the active one.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Next {
    pub(crate) size: Size,
    pub(crate) reasons: Vec<String>,
}

/// Fixed settings win. Memory stays as it is until the guest reserves what
/// it does not need: before that, the Mac would back all of it over time.
pub(crate) fn next(settings: &Settings, active: Size, record: &Record, mac: Mac) -> Next {
    let mut reasons = Vec::new();
    let memory_mib = match settings.memory_mib {
        Sizing::Fixed(mib) => mib,
        Sizing::Auto if record.reserves_memory => {
            let most = settings.autosize.memory_mib.max.min(mac.memory_mib);
            reasons.push(format!(
                "memory: opens on demand, up to {}",
                format_mib(most)
            ));
            most
        }
        Sizing::Auto => clamp(active.memory_mib, settings.autosize.memory_mib),
    };
    let disk_gib = match settings.disk_gib {
        Sizing::Fixed(gib) => gib,
        Sizing::Auto => match record.disk_used_percent {
            Some(used) if used > DISK_GROW_PERCENT => {
                reasons.push(format!("disk: {used:.0}% full"));
                clamp(
                    (active.disk_gib as f64 * DISK_GROWTH).ceil() as u64,
                    settings.autosize.disk_gib,
                )
            }
            _ => active.disk_gib,
        },
    };
    Next {
        size: Size {
            cpus: cpus(settings, mac),
            memory_mib,
            // A disk never shrinks: its blocks would be cut off.
            disk_gib: disk_gib.max(active.disk_gib),
        },
        reasons,
    }
}

/// CPUs of a VM: a fixed count, else the most allowed.
pub(super) fn cpus(settings: &Settings, mac: Mac) -> u32 {
    match settings.cpus {
        Sizing::Fixed(cpus) => cpus,
        Sizing::Auto => settings.autosize.cpus.max.min(mac.cpus),
    }
}

fn clamp<T: Ord + Copy>(value: T, bounds: Bounds<T>) -> T {
    value.clamp(bounds.min, bounds.max)
}
