//! `projects/default/docker/activity.json`: when the default Docker VM was
//! last used. Every use writes it; idle-stop reads it.
use super::state_file;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use time::OffsetDateTime;

/// RFC 3339 timestamp; `None` until the first use.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Activity {
    pub(crate) last_used: Option<String>,
}

pub(super) fn path(state_dir: &Path) -> PathBuf {
    state_file::path(state_dir, "activity.json")
}

pub(crate) fn load(state_dir: &Path) -> Activity {
    state_file::read(&path(state_dir))
}

/// Records a use of the default Docker VM now.
pub(crate) fn touch(state_dir: &Path) -> Result<(), String> {
    let now = state_file::timestamp(OffsetDateTime::now_utc())?;
    state_file::update(&path(state_dir), |activity: &mut Activity| {
        activity.last_used = Some(now)
    })
}
