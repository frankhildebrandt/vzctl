//! Network and write operations on checkouts: fetch (cloning a missing managed
//! source) and fast-forward pull. Never resets, forces or touches dirty trees.
use super::checkout::{Checkout, Origin};
use super::git::{git, git_global, LOCAL_TIMEOUT, NETWORK_TIMEOUT};
use super::inspect::{inspect, SourceState, SourceStatus};
use serde::Serialize;
use std::fs;
use std::time::Duration;

/// Fetches the source's remote and returns the fresh status. A missing
/// managed clone is cloned; a missing local checkout is only reported.
pub(crate) fn fetch(checkout: &Checkout) -> SourceStatus {
    let result = match (&checkout.origin, checkout.dir.exists()) {
        (Origin::Managed { url }, false) => clone(checkout, url, NETWORK_TIMEOUT),
        (_, true) => align_managed_remote(checkout)
            .and_then(|_| {
                git(
                    &checkout.dir,
                    &["fetch", "--quiet", "--prune"],
                    NETWORK_TIMEOUT,
                )
            })
            .and_then(|_| align_managed_branch(checkout)),
        (Origin::Local, false) => Ok(()),
    };
    match result {
        Ok(()) => inspect(checkout),
        Err(error) => {
            let mut status = inspect(checkout);
            status.state = SourceState::Error;
            status.error = Some(error);
            // A fetch can fail without changing the worktree. Keep the temporary
            // selection and return branch visible during a network outage.
            status
        }
    }
}

/// Clones next to the checkout and renames it into place, so a clone killed at
/// the timeout never looks like an existing checkout to the next fetch.
pub(super) fn clone(checkout: &Checkout, url: &str, timeout: Duration) -> Result<(), String> {
    let branch = checkout
        .branch
        .as_deref()
        .ok_or("managed source needs a fixed branch")?;
    if let Some(parent) = checkout.dir.parent() {
        fs::create_dir_all(parent)
            .map_err(|error| format!("cannot create {}: {error}", parent.display()))?;
    }
    let partial =
        checkout
            .dir
            .with_file_name(format!(".{}.clone-{}", checkout.name, std::process::id()));
    let target = partial.to_string_lossy();
    let result = git_global(
        &["clone", "--quiet", "--branch", branch, "--", url, &target],
        timeout,
    )
    .and_then(|_| {
        fs::rename(&partial, &checkout.dir)
            .map_err(|error| format!("cannot create {}: {error}", checkout.dir.display()))
    });
    if result.is_err() {
        let _ = fs::remove_dir_all(&partial);
    }
    result
}

/// A managed clone follows its configured `url` after a config change.
fn align_managed_remote(checkout: &Checkout) -> Result<(), String> {
    let Origin::Managed { url } = &checkout.origin else {
        return Ok(());
    };
    git(
        &checkout.dir,
        &["remote", "set-url", "--", "origin", url],
        LOCAL_TIMEOUT,
    )
    .map(|_| ())
}

/// A managed clone follows its configured branch after a config change.
/// Switching only happens on a clean tree; a local checkout is never switched.
fn align_managed_branch(checkout: &Checkout) -> Result<(), String> {
    let (Origin::Managed { .. }, Some(branch)) = (&checkout.origin, &checkout.branch) else {
        return Ok(());
    };
    let status = inspect(checkout);
    if status.state != SourceState::WrongBranch || status.dirty {
        return Ok(());
    }
    git(&checkout.dir, &["switch", "--quiet", branch], LOCAL_TIMEOUT).map(|_| ())
}

/// What a fast-forward attempt did.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum PullResult {
    Pulled,
    /// Nothing to pull, or the state forbids it (dirty, diverged, …).
    Skipped,
    /// An update was available but `git merge --ff-only` failed.
    Failed,
}

/// Result of a fast-forward attempt for one source.
#[derive(Clone, Debug, Serialize)]
pub(crate) struct PullOutcome {
    pub(crate) name: String,
    pub(crate) result: PullResult,
    pub(crate) from: Option<String>,
    pub(crate) to: Option<String>,
    /// Why nothing was pulled (state or git error).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) reason: Option<String>,
}

/// Fast-forwards the checkout to its upstream if — and only if — the status
/// says an update is available (clean, not diverged, on the right branch).
pub(crate) fn pull(checkout: &Checkout) -> PullOutcome {
    let before = inspect(checkout);
    let mut outcome = PullOutcome {
        name: checkout.name.clone(),
        result: PullResult::Skipped,
        from: before.head.clone(),
        to: before.head.clone(),
        reason: None,
    };
    if before.state != SourceState::UpdateAvailable {
        outcome.reason = Some(skip_reason(&before));
        return outcome;
    }
    match git(
        &checkout.dir,
        &["merge", "--ff-only", "--quiet", "@{upstream}"],
        LOCAL_TIMEOUT,
    ) {
        Ok(_) => {
            outcome.result = PullResult::Pulled;
            outcome.to = inspect(checkout).head;
        }
        Err(error) => {
            outcome.result = PullResult::Failed;
            outcome.reason = Some(error);
        }
    }
    outcome
}

fn skip_reason(status: &SourceStatus) -> String {
    match status.state {
        SourceState::UpToDate => "up to date".into(),
        SourceState::Dirty => "local changes in tracked files".into(),
        SourceState::Diverged => format!(
            "diverged ({} ahead, {} behind); merge manually",
            status.ahead, status.behind
        ),
        SourceState::Detached => "detached HEAD".into(),
        SourceState::WrongBranch => format!(
            "checked out {} instead of {}",
            status.branch.as_deref().unwrap_or("?"),
            status.tracking
        ),
        SourceState::NoUpstream => "branch has no upstream".into(),
        SourceState::Missing => "checkout missing".into(),
        SourceState::Error => status.error.clone().unwrap_or_else(|| "git error".into()),
        SourceState::UpdateAvailable => "update available".into(),
    }
}
