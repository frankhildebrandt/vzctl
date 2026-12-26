//! Host settings of the default Docker VM (`config/default-docker.yaml`).
//! Missing keys use the defaults below; `auto` sizes follow the bounds in `autosize`.
use crate::units::{format_duration, format_gib, format_mib};
use serde_json::{json, Value as JsonValue};
use std::time::Duration;

/// A fixed resource size, or `auto` to let autosizing choose within bounds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Sizing<T> {
    Auto,
    Fixed(T),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Bounds<T> {
    pub(crate) min: T,
    pub(crate) max: T,
}

impl<T: PartialOrd + Copy> Bounds<T> {
    pub(super) fn contains(&self, value: T) -> bool {
        self.min <= value && value <= self.max
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Autosize {
    pub(crate) cpus: Bounds<u32>,
    pub(crate) memory_mib: Bounds<u64>,
    pub(crate) disk_gib: Bounds<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Prune {
    pub(crate) every: Duration,
    pub(crate) stopped_containers_after: Duration,
    pub(crate) build_cache_after: Duration,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Trim {
    AfterPrune,
    Never,
}

impl Trim {
    pub(super) fn as_str(self) -> &'static str {
        match self {
            Self::AfterPrune => "afterPrune",
            Self::Never => "never",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Settings {
    pub(crate) enabled: bool,
    /// Sealed image alias the VM is cloned from (as `vm create --from`).
    pub(crate) image: String,
    pub(crate) cpus: Sizing<u32>,
    pub(crate) memory_mib: Sizing<u64>,
    pub(crate) disk_gib: Sizing<u64>,
    pub(crate) autosize: Autosize,
    /// Zero means the VM is never stopped for idleness.
    pub(crate) idle_stop: Duration,
    pub(crate) prune: Prune,
    pub(crate) trim: Trim,
    /// Folders of the Mac the VM sees at the same path (`~` allowed).
    pub(crate) shares: Vec<String>,
}

/// Resources of the VM: what it is created with, or what it runs with.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Size {
    pub(crate) cpus: u32,
    pub(crate) memory_mib: u64,
    pub(crate) disk_gib: u64,
}

const HOUR: u64 = 3600;

/// Size of a new VM whose sizes are `auto`.
const START: Size = Size {
    cpus: 2,
    memory_mib: 4096,
    disk_gib: 60,
};

/// Hard limits for any configured size.
pub(super) const CPU_LIMITS: Bounds<u32> = Bounds { min: 1, max: 64 };
pub(super) const MEMORY_LIMITS_MIB: Bounds<u64> = Bounds {
    min: 1024,
    max: 1024 * 1024,
};
pub(super) const DISK_LIMITS_GIB: Bounds<u64> = Bounds { min: 20, max: 4096 };
pub(super) const MIN_IDLE_STOP: Duration = Duration::from_secs(300);
pub(super) const MIN_PRUNE_EVERY: Duration = Duration::from_secs(HOUR);

impl Default for Settings {
    fn default() -> Self {
        Self {
            enabled: true,
            image: "ubuntu-latest".into(),
            cpus: Sizing::Auto,
            memory_mib: Sizing::Auto,
            disk_gib: Sizing::Auto,
            autosize: Autosize {
                cpus: Bounds { min: 2, max: 6 },
                memory_mib: Bounds {
                    min: 2048,
                    max: 12 * 1024,
                },
                disk_gib: Bounds { min: 40, max: 200 },
            },
            idle_stop: Duration::from_secs(1800),
            prune: Prune {
                every: Duration::from_secs(24 * HOUR),
                stopped_containers_after: Duration::from_secs(24 * HOUR),
                build_cache_after: Duration::from_secs(168 * HOUR),
            },
            trim: Trim::AfterPrune,
            shares: vec!["~".into()],
        }
    }
}

impl Settings {
    /// Size of a new VM: fixed sizes as set, `auto` ones start at [`START`]
    /// kept within the autosize bounds. The second start uses the full size.
    pub(crate) fn start_size(&self) -> Size {
        Size {
            cpus: pick(self.cpus, START.cpus, self.autosize.cpus),
            memory_mib: pick(self.memory_mib, START.memory_mib, self.autosize.memory_mib),
            disk_gib: pick(self.disk_gib, START.disk_gib, self.autosize.disk_gib),
        }
    }

    /// Canonical form, the same shape and spelling as the YAML file.
    pub(crate) fn to_json(&self) -> JsonValue {
        json!({
            "enabled": self.enabled,
            "image": self.image,
            "cpus": sizing(self.cpus, |cpus| json!(cpus)),
            "memory": sizing(self.memory_mib, |mib| json!(format_mib(mib))),
            "disk": sizing(self.disk_gib, |gib| json!(format_gib(gib))),
            "autosize": {
                "cpus": [self.autosize.cpus.min, self.autosize.cpus.max],
                "memory": [format_mib(self.autosize.memory_mib.min), format_mib(self.autosize.memory_mib.max)],
                "disk": [format_gib(self.autosize.disk_gib.min), format_gib(self.autosize.disk_gib.max)],
            },
            "idleStop": format_duration(self.idle_stop),
            "prune": {
                "every": format_duration(self.prune.every),
                "stoppedContainersAfter": format_duration(self.prune.stopped_containers_after),
                "buildCacheAfter": format_duration(self.prune.build_cache_after),
            },
            "trim": self.trim.as_str(),
            "shares": self.shares,
        })
    }
}

fn pick<T: Ord + Copy>(sizing: Sizing<T>, start: T, bounds: Bounds<T>) -> T {
    match sizing {
        Sizing::Auto => start.clamp(bounds.min, bounds.max),
        Sizing::Fixed(value) => value,
    }
}

fn sizing<T: Copy>(value: Sizing<T>, fixed: impl Fn(T) -> JsonValue) -> JsonValue {
    match value {
        Sizing::Auto => json!("auto"),
        Sizing::Fixed(value) => fixed(value),
    }
}
