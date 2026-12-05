//! JSON state files of the default Docker VM (`activity.json`,
//! `maintenance.json`): locked atomic updates and RFC 3339 timestamps.
use crate::config::update_file_locked;
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};
use time::format_description::well_known::Rfc3339;
use time::OffsetDateTime;

/// `projects/default/docker/<name>`.
pub(super) fn path(state_dir: &Path, name: &str) -> PathBuf {
    crate::docker::context::project_docker_dir(state_dir, super::PROJECT).join(name)
}

/// RFC 3339 form used in every state file.
pub(super) fn timestamp(at: OffsetDateTime) -> Result<String, String> {
    at.format(&Rfc3339)
        .map_err(|error| format!("cannot format time: {error}"))
}

/// Parses a [`timestamp`]; `None` for absent or foreign text.
pub(super) fn parse_timestamp(text: Option<&str>) -> Option<OffsetDateTime> {
    OffsetDateTime::parse(text?, &Rfc3339).ok()
}

/// Reads a state file; missing or unreadable means nothing recorded yet.
pub(super) fn read<T: Default + for<'de> Deserialize<'de>>(path: &Path) -> T {
    fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

/// Changes a state file under its lock; unreadable content starts over.
pub(super) fn update<T>(path: &Path, change: impl FnOnce(&mut T)) -> Result<(), String>
where
    T: Default + Serialize + for<'de> Deserialize<'de>,
{
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .map_err(|error| format!("cannot create {}: {error}", parent.display()))?;
    }
    update_file_locked(path, |current: Option<String>| {
        let mut value: T = current
            .and_then(|text| serde_json::from_str(&text).ok())
            .unwrap_or_default();
        change(&mut value);
        let text = serde_json::to_string_pretty(&value).expect("state serializes");
        Ok::<_, String>((format!("{text}\n"), ()))
    })
}
