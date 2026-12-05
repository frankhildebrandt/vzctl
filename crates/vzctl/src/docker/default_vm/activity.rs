//! `projects/default/docker/activity.json`: when the default Docker VM was
//! last used, pruned and trimmed. Idle-stop and maintenance (D4) read it.
use crate::config::update_file_locked;
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};
use time::format_description::well_known::Rfc3339;
use time::OffsetDateTime;

/// RFC 3339 timestamps; `None` until the event first happens.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Activity {
    pub(crate) last_used: Option<String>,
    pub(crate) last_prune: Option<String>,
    pub(crate) last_trim: Option<String>,
}

pub(super) fn path(state_dir: &Path) -> PathBuf {
    crate::docker::context::project_docker_dir(state_dir, super::PROJECT).join("activity.json")
}

/// Recorded activity; a missing or unreadable file counts as none yet.
pub(crate) fn load(state_dir: &Path) -> Activity {
    fs::read(path(state_dir))
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

/// Records a use of the default Docker VM now.
pub(crate) fn touch(state_dir: &Path) -> Result<(), String> {
    let now = OffsetDateTime::now_utc()
        .format(&Rfc3339)
        .map_err(|error| format!("cannot format time: {error}"))?;
    let path = path(state_dir);
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .map_err(|error| format!("cannot create {}: {error}", parent.display()))?;
    }
    update_file_locked(&path, |current: Option<String>| {
        let mut activity: Activity = current
            .and_then(|text| serde_json::from_str(&text).ok())
            .unwrap_or_default();
        activity.last_used = Some(now);
        let text = serde_json::to_string_pretty(&activity).expect("activity serializes");
        Ok::<_, String>((format!("{text}\n"), ()))
    })
}
