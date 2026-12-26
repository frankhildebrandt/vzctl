//! Reads `default-docker.yaml` into [`Settings`], collecting every problem
//! as `key: message` instead of stopping at the first one.
use super::settings::{
    Bounds, Settings, Sizing, Trim, CPU_LIMITS, DISK_LIMITS_GIB, MEMORY_LIMITS_MIB, MIN_IDLE_STOP,
    MIN_PRUNE_EVERY,
};
use super::shares::resolve;
use crate::units::{format_duration, parse_duration, parse_gib, parse_mib};
use serde_yaml::{Mapping, Value};
use std::time::Duration;

/// Settings from the file's YAML (`null` for a missing or empty file);
/// keys that are absent keep their defaults.
pub(crate) fn settings(document: &Value) -> Result<Settings, Vec<String>> {
    let mut reader = Reader {
        settings: Settings::default(),
        issues: Vec::new(),
    };
    match document {
        Value::Null => {}
        Value::Mapping(map) => reader.top(map),
        _ => reader.issue("$", "expected a mapping"),
    }
    reader.check_limits();
    if reader.issues.is_empty() {
        Ok(reader.settings)
    } else {
        Err(reader.issues)
    }
}

struct Reader {
    settings: Settings,
    issues: Vec<String>,
}

impl Reader {
    fn issue(&mut self, key: &str, message: impl AsRef<str>) {
        self.issues.push(format!("{key}: {}", message.as_ref()));
    }

    /// `parse(value)`, or an issue naming what `key` expects.
    fn read<T>(
        &mut self,
        key: &str,
        value: &Value,
        expected: &str,
        parse: impl Fn(&Value) -> Option<T>,
    ) -> Option<T> {
        let parsed = parse(value);
        if parsed.is_none() {
            self.issue(key, format!("expected {expected}"));
        }
        parsed
    }

    fn top(&mut self, map: &Mapping) {
        for (key, value) in map {
            let key = key.as_str().unwrap_or("?");
            match key {
                "enabled" => {
                    if let Some(v) = self.read(key, value, "true or false", Value::as_bool) {
                        self.settings.enabled = v;
                    }
                }
                "image" => {
                    if let Some(v) = self.read(key, value, "a sealed image alias", image) {
                        self.settings.image = v;
                    }
                }
                "cpus" => {
                    if let Some(v) =
                        self.read(key, value, "auto or a CPU count", |v| sizing(v, cpus))
                    {
                        self.settings.cpus = v;
                    }
                }
                "memory" => {
                    if let Some(v) =
                        self.read(key, value, "auto or a size like 4GiB", |v| sizing(v, mib))
                    {
                        self.settings.memory_mib = v;
                    }
                }
                "disk" => {
                    if let Some(v) =
                        self.read(key, value, "auto or a size like 60G", |v| sizing(v, gib))
                    {
                        self.settings.disk_gib = v;
                    }
                }
                "idleStop" => {
                    if let Some(v) = self.read(key, value, "0 or a duration like 30m", duration) {
                        self.settings.idle_stop = v;
                    }
                }
                "trim" => {
                    if let Some(v) = self.read(key, value, "afterPrune or never", trim) {
                        self.settings.trim = v;
                    }
                }
                "shares" => {
                    if let Some(v) = self.read(
                        key,
                        value,
                        "a list of folders below /Users or /Volumes, e.g. [~]",
                        shares,
                    ) {
                        self.settings.shares = v;
                    }
                }
                "autosize" => self.nested(key, value, Self::autosize),
                "prune" => self.nested(key, value, Self::prune),
                other => self.issue(other, "unknown key"),
            }
        }
    }

    fn nested(&mut self, key: &str, value: &Value, read: fn(&mut Self, &str, &Value)) {
        let Some(map) = value.as_mapping() else {
            return self.issue(key, "expected a mapping");
        };
        for (child, value) in map {
            read(
                self,
                &format!("{key}.{}", child.as_str().unwrap_or("?")),
                value,
            );
        }
    }

    fn autosize(&mut self, key: &str, value: &Value) {
        match key {
            "autosize.cpus" => {
                if let Some(v) = self.read(key, value, "[min, max] CPU counts", |v| bounds(v, cpus))
                {
                    self.settings.autosize.cpus = v;
                }
            }
            "autosize.memory" => {
                if let Some(v) =
                    self.read(key, value, "[min, max] sizes like 2GiB", |v| bounds(v, mib))
                {
                    self.settings.autosize.memory_mib = v;
                }
            }
            "autosize.disk" => {
                if let Some(v) =
                    self.read(key, value, "[min, max] sizes like 40G", |v| bounds(v, gib))
                {
                    self.settings.autosize.disk_gib = v;
                }
            }
            other => self.issue(other, "unknown key"),
        }
    }

    fn prune(&mut self, key: &str, value: &Value) {
        let field: fn(&mut Settings) -> &mut Duration = match key {
            "prune.every" => |s| &mut s.prune.every,
            "prune.stoppedContainersAfter" => |s| &mut s.prune.stopped_containers_after,
            "prune.buildCacheAfter" => |s| &mut s.prune.build_cache_after,
            other => return self.issue(other, "unknown key"),
        };
        if let Some(v) = self.read(key, value, "0 or a duration like 24h", duration) {
            *field(&mut self.settings) = v;
        }
    }

    /// Sizes inside the hard limits, `min ≤ max`, and sane intervals.
    fn check_limits(&mut self) {
        let s = self.settings.clone();
        self.fixed("cpus", s.cpus, CPU_LIMITS, |v| v.to_string());
        self.fixed("memory", s.memory_mib, MEMORY_LIMITS_MIB, |v| {
            format!("{v}MiB")
        });
        self.fixed("disk", s.disk_gib, DISK_LIMITS_GIB, |v| format!("{v}G"));
        self.bounds("autosize.cpus", s.autosize.cpus, CPU_LIMITS, |v| {
            v.to_string()
        });
        self.bounds(
            "autosize.memory",
            s.autosize.memory_mib,
            MEMORY_LIMITS_MIB,
            |v| format!("{v}MiB"),
        );
        self.bounds("autosize.disk", s.autosize.disk_gib, DISK_LIMITS_GIB, |v| {
            format!("{v}G")
        });
        if !s.idle_stop.is_zero() && s.idle_stop < MIN_IDLE_STOP {
            self.issue(
                "idleStop",
                format!(
                    "must be 0 (never) or at least {}",
                    format_duration(MIN_IDLE_STOP)
                ),
            );
        }
        if s.prune.every < MIN_PRUNE_EVERY {
            self.issue(
                "prune.every",
                format!("must be at least {}", format_duration(MIN_PRUNE_EVERY)),
            );
        }
    }

    fn fixed<T: PartialOrd + Copy>(
        &mut self,
        key: &str,
        value: Sizing<T>,
        limits: Bounds<T>,
        show: fn(T) -> String,
    ) {
        if let Sizing::Fixed(value) = value {
            if !limits.contains(value) {
                self.issue(
                    key,
                    format!(
                        "must be between {} and {}",
                        show(limits.min),
                        show(limits.max)
                    ),
                );
            }
        }
    }

    fn bounds<T: PartialOrd + Copy>(
        &mut self,
        key: &str,
        value: Bounds<T>,
        limits: Bounds<T>,
        show: fn(T) -> String,
    ) {
        if value.min > value.max {
            self.issue(key, "min must not exceed max");
        } else if !limits.contains(value.min) || !limits.contains(value.max) {
            self.issue(
                key,
                format!(
                    "must stay between {} and {}",
                    show(limits.min),
                    show(limits.max)
                ),
            );
        }
    }
}

fn image(value: &Value) -> Option<String> {
    let text = value.as_str()?;
    let valid = text.len() <= 64
        && text
            .as_bytes()
            .first()
            .is_some_and(u8::is_ascii_alphanumeric)
        && text
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c));
    valid.then(|| text.to_string())
}

fn sizing<T>(value: &Value, fixed: fn(&Value) -> Option<T>) -> Option<Sizing<T>> {
    if value.as_str() == Some("auto") {
        return Some(Sizing::Auto);
    }
    fixed(value).map(Sizing::Fixed)
}

fn bounds<T>(value: &Value, element: fn(&Value) -> Option<T>) -> Option<Bounds<T>> {
    match value.as_sequence()?.as_slice() {
        [min, max] => Some(Bounds {
            min: element(min)?,
            max: element(max)?,
        }),
        _ => None,
    }
}

fn cpus(value: &Value) -> Option<u32> {
    value.as_u64().and_then(|n| u32::try_from(n).ok())
}

fn mib(value: &Value) -> Option<u64> {
    value.as_str().and_then(parse_mib)
}

fn gib(value: &Value) -> Option<u64> {
    value.as_str().and_then(parse_gib)
}

fn duration(value: &Value) -> Option<Duration> {
    match value {
        Value::Number(number) if number.as_u64() == Some(0) => Some(Duration::ZERO),
        Value::String(text) => parse_duration(text),
        _ => None,
    }
}

/// YAML reads a bare `~` as null, so null means the home folder.
fn shares(value: &Value) -> Option<Vec<String>> {
    value
        .as_sequence()?
        .iter()
        .map(|entry| {
            let entry = if entry.is_null() {
                "~"
            } else {
                entry.as_str()?
            };
            resolve(entry).map(|_| entry.to_string())
        })
        .collect()
}

fn trim(value: &Value) -> Option<Trim> {
    match value.as_str()? {
        "afterPrune" => Some(Trim::AfterPrune),
        "never" => Some(Trim::Never),
        _ => None,
    }
}
