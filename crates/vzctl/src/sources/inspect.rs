//! Read-only status of a checkout against its upstream (no network access).
use super::checkout::{Checkout, Origin};
use super::git::{git, LOCAL_TIMEOUT};
use serde::Serialize;

/// Newest upstream commits reported per source.
const MAX_COMMITS: usize = 20;

/// Whether — and why not — a source can be fast-forwarded.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum SourceState {
    UpToDate,
    UpdateAvailable,
    /// Behind, but tracked files have local changes (e.g. a UI edit).
    Dirty,
    /// Behind and ahead at once; needs a manual merge or rebase.
    Diverged,
    Detached,
    /// The checked-out branch differs from the configured one.
    WrongBranch,
    NoUpstream,
    Missing,
    Error,
}

impl SourceState {
    /// The snake_case wire name, as serialized.
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            SourceState::UpToDate => "up_to_date",
            SourceState::UpdateAvailable => "update_available",
            SourceState::Dirty => "dirty",
            SourceState::Diverged => "diverged",
            SourceState::Detached => "detached",
            SourceState::WrongBranch => "wrong_branch",
            SourceState::NoUpstream => "no_upstream",
            SourceState::Missing => "missing",
            SourceState::Error => "error",
        }
    }
}

#[derive(Clone, Debug, Serialize)]
pub(crate) struct Commit {
    pub(crate) sha: String,
    pub(crate) subject: String,
    pub(crate) author: String,
    pub(crate) date: String,
}

#[derive(Clone, Debug, Serialize)]
pub(crate) struct SourceStatus {
    pub(crate) name: String,
    pub(crate) kind: &'static str,
    pub(crate) dir: String,
    /// Configured branch, `auto` when following the checkout.
    pub(crate) tracking: String,
    pub(crate) branch: Option<String>,
    pub(crate) head: Option<String>,
    pub(crate) upstream: Option<String>,
    pub(crate) ahead: u32,
    pub(crate) behind: u32,
    pub(crate) dirty: bool,
    pub(crate) state: SourceState,
    pub(crate) commits: Vec<Commit>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) temporary_branch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) return_branch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) error: Option<String>,
}

impl SourceStatus {
    fn new(checkout: &Checkout, state: SourceState) -> Self {
        Self {
            name: checkout.name.clone(),
            kind: checkout.origin.kind(),
            dir: checkout.dir.display().to_string(),
            tracking: checkout.branch.clone().unwrap_or_else(|| "auto".into()),
            branch: None,
            head: None,
            upstream: None,
            ahead: 0,
            behind: 0,
            dirty: false,
            state,
            commits: Vec::new(),
            temporary_branch: None,
            return_branch: None,
            error: None,
        }
    }

    pub(crate) fn failed(checkout: &Checkout, error: String) -> Self {
        Self {
            error: Some(error),
            ..Self::new(checkout, SourceState::Error)
        }
    }
}

/// Status from local refs only; run a fetch first for fresh upstream data.
pub(crate) fn inspect(checkout: &Checkout) -> SourceStatus {
    if !is_repository(checkout) {
        return SourceStatus::new(checkout, SourceState::Missing);
    }
    inspect_repository(checkout).unwrap_or_else(|error| SourceStatus::failed(checkout, error))
}

fn is_repository(checkout: &Checkout) -> bool {
    checkout.dir.is_dir() && git(&checkout.dir, &["rev-parse", "--git-dir"], LOCAL_TIMEOUT).is_ok()
}

fn inspect_repository(checkout: &Checkout) -> Result<SourceStatus, String> {
    let dir = &checkout.dir;
    let mut status = SourceStatus::new(checkout, SourceState::UpToDate);
    let head = git(dir, &["rev-parse", "HEAD"], LOCAL_TIMEOUT)?;
    status.head = Some(head.clone());
    status.dirty = !git(
        dir,
        &["status", "--porcelain", "--untracked-files=no"],
        LOCAL_TIMEOUT,
    )?
    .is_empty();
    let Ok(branch) = git(
        dir,
        &["symbolic-ref", "--short", "-q", "HEAD"],
        LOCAL_TIMEOUT,
    ) else {
        status.state = SourceState::Detached;
        if checkout.origin == Origin::Local {
            if let Some((temporary, original)) = super::temporary::active_branches(dir, &head) {
                status.temporary_branch = Some(temporary);
                status.return_branch = Some(original);
            }
        }
        return Ok(status);
    };
    status.branch = Some(branch.clone());
    if checkout
        .branch
        .as_ref()
        .is_some_and(|wanted| *wanted != branch)
    {
        status.state = SourceState::WrongBranch;
        return Ok(status);
    }
    let Ok(upstream) = git(
        dir,
        &[
            "rev-parse",
            "--abbrev-ref",
            "--symbolic-full-name",
            "@{upstream}",
        ],
        LOCAL_TIMEOUT,
    ) else {
        status.state = SourceState::NoUpstream;
        return Ok(status);
    };
    status.upstream = Some(upstream);
    (status.ahead, status.behind) = ahead_behind(checkout)?;
    status.state = classify(status.ahead, status.behind, status.dirty);
    if status.behind > 0 {
        status.commits = upstream_commits(checkout)?;
    }
    Ok(status)
}

/// Only the "behind" direction matters for updating; local commits alone are fine.
fn classify(ahead: u32, behind: u32, dirty: bool) -> SourceState {
    match (ahead, behind, dirty) {
        (_, 0, _) => SourceState::UpToDate,
        (0, _, false) => SourceState::UpdateAvailable,
        (0, _, true) => SourceState::Dirty,
        _ => SourceState::Diverged,
    }
}

fn ahead_behind(checkout: &Checkout) -> Result<(u32, u32), String> {
    let counts = git(
        &checkout.dir,
        &["rev-list", "--left-right", "--count", "HEAD...@{upstream}"],
        LOCAL_TIMEOUT,
    )?;
    let mut parts = counts.split_whitespace().map(str::parse::<u32>);
    match (parts.next(), parts.next()) {
        (Some(Ok(ahead)), Some(Ok(behind))) => Ok((ahead, behind)),
        _ => Err(format!("unexpected rev-list output: {counts:?}")),
    }
}

fn upstream_commits(checkout: &Checkout) -> Result<Vec<Commit>, String> {
    let limit = format!("-n{MAX_COMMITS}");
    let log = git(
        &checkout.dir,
        &[
            "log",
            &limit,
            "--format=%H%x1f%s%x1f%an%x1f%aI",
            "HEAD..@{upstream}",
        ],
        LOCAL_TIMEOUT,
    )?;
    Ok(log.lines().filter_map(parse_commit).collect())
}

fn parse_commit(line: &str) -> Option<Commit> {
    let mut fields = line.split('\x1f');
    Some(Commit {
        sha: fields.next()?.to_string(),
        subject: fields.next()?.to_string(),
        author: fields.next()?.to_string(),
        date: fields.next()?.to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wire_names_match_serde() {
        for state in [
            SourceState::UpToDate,
            SourceState::UpdateAvailable,
            SourceState::Dirty,
            SourceState::Diverged,
            SourceState::Detached,
            SourceState::WrongBranch,
            SourceState::NoUpstream,
            SourceState::Missing,
            SourceState::Error,
        ] {
            assert_eq!(serde_json::to_value(state).unwrap(), state.as_str());
        }
    }

    #[test]
    fn behind_decides_whether_an_update_is_possible() {
        assert_eq!(classify(0, 0, true), SourceState::UpToDate);
        assert_eq!(classify(3, 0, false), SourceState::UpToDate);
        assert_eq!(classify(0, 2, false), SourceState::UpdateAvailable);
        assert_eq!(classify(0, 2, true), SourceState::Dirty);
        assert_eq!(classify(1, 2, false), SourceState::Diverged);
    }
}
