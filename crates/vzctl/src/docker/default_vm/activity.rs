//! `projects/default/docker/activity.json`: when the default Docker VM was
//! last used. The directory stays stable across atomic activity file updates.
use super::state_file;
use crate::exit::EXIT_OPERATION;
use crate::failure::Failure;
use serde::{Deserialize, Serialize};
use std::fs::{self, File, TryLockError};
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

pub(super) fn last_used(state_dir: &Path) -> Option<OffsetDateTime> {
    state_file::parse_timestamp(load(state_dir).last_used.as_deref())
}

fn directory(state_dir: &Path) -> PathBuf {
    crate::docker::context::project_docker_dir(state_dir, super::PROJECT)
}

fn lock_error(error: std::io::Error) -> Failure {
    Failure::new(
        EXIT_OPERATION,
        format!("cannot lock default Docker activity: {error}"),
    )
}

fn open_directory(state_dir: &Path) -> Result<File, Failure> {
    let dir = directory(state_dir);
    fs::create_dir_all(&dir).map_err(lock_error)?;
    File::open(dir).map_err(lock_error)
}

/// Keep idle-stop out until readiness and lastUsed have both been handled.
/// Concurrent users can share the lock. Process exit releases it on failure.
pub(super) fn begin_use(state_dir: &Path) -> Result<File, Failure> {
    let dir = open_directory(state_dir)?;
    dir.lock_shared().map_err(lock_error)?;
    Ok(dir)
}

/// Never queue an idle-stop behind a user who is bringing Docker up.
pub(super) fn try_idle(state_dir: &Path) -> Result<Option<File>, Failure> {
    let dir = open_directory(state_dir)?;
    match dir.try_lock() {
        Ok(()) => Ok(Some(dir)),
        Err(TryLockError::WouldBlock) => Ok(None),
        Err(TryLockError::Error(error)) => Err(lock_error(error)),
    }
}

/// Avoid probing a half-started guest. Dry runs must leave no files behind.
pub(super) fn busy(state_dir: &Path) -> Result<bool, Failure> {
    Ok(directory(state_dir).is_dir() && try_idle(state_dir)?.is_none())
}

/// Records a use of the default Docker VM now.
pub(crate) fn touch(state_dir: &Path) -> Result<(), String> {
    let now = state_file::timestamp(OffsetDateTime::now_utc())?;
    state_file::update(&path(state_dir), |activity: &mut Activity| {
        activity.last_used = Some(now)
    })
}
