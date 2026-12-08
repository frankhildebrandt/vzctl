//! A temporary checkout detaches HEAD. A record in this worktree's Git
//! directory keeps the original branch available across supervisor restarts.
use super::checkout::Checkout;
use super::git::{git, LOCAL_TIMEOUT};
use super::worktree::{branch_name, metadata_path, Worktree, WorktreeError, LOCAL_REFS};
use crate::config::write_durable;
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::Path;

#[derive(Clone, Deserialize, Serialize)]
struct Selection {
    full_ref: String,
    commit: String,
}

#[derive(Deserialize, Serialize)]
struct Record {
    original: String,
    selection: Selection,
    /// A failed or interrupted second switch can leave HEAD at the last selection.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    previous: Option<Selection>,
}

impl Record {
    fn active(&self, dir: &Path, head: &str) -> Option<&Selection> {
        let mut selections = std::iter::once(&self.selection).chain(self.previous.as_ref());
        selections
            .clone()
            .find(|selection| selection.commit == head)
            .or_else(|| {
                selections.rfind(|selection| {
                    git(
                        dir,
                        &["merge-base", "--is-ancestor", &selection.commit, head],
                        LOCAL_TIMEOUT,
                    )
                    .is_ok()
                })
            })
    }
}

pub(super) fn active_branches(dir: &Path, head: &str) -> Option<(String, String)> {
    let record = read_record(&metadata_path(dir).ok()?)?;
    let current = branch_name(&record.active(dir, head)?.full_ref)?;
    let original = record.original.strip_prefix(LOCAL_REFS)?;
    Some((current.to_owned(), original.to_owned()))
}

pub(crate) fn switch(
    checkout: &Checkout,
    config: &Path,
    full_ref: &str,
) -> Result<(), WorktreeError> {
    let worktree = Worktree::open(checkout)?;
    let _lock = worktree.lock()?;
    worktree.ensure_clean()?;
    if branch_name(full_ref).is_none() {
        return Err(WorktreeError::new(
            "source_worktree",
            "select a local or remote branch ref",
        ));
    }
    let commit = worktree.git(&["show-ref", "--verify", "--hash", "--", full_ref])?;
    let (original, previous) = match attached_branch(&worktree) {
        Some(branch) => (branch, None),
        None => {
            let (record, selection) = active_record(&worktree)?;
            (record.original, Some(selection))
        }
    };
    worktree.protect_config(config, &commit)?;
    let record = Record {
        original,
        selection: Selection {
            full_ref: full_ref.into(),
            commit: commit.clone(),
        },
        previous,
    };
    // Record the transition before detaching. On failure the previous
    // selection still identifies HEAD, or HEAD is still attached.
    let bytes = serde_json::to_vec(&record).map_err(|error| error.to_string())?;
    write_durable(&worktree.metadata, &bytes)?;
    switch_to(&worktree, "--detach", &commit)
}

pub(crate) fn return_to_branch(checkout: &Checkout, config: &Path) -> Result<(), WorktreeError> {
    let worktree = Worktree::open(checkout)?;
    let _lock = worktree.lock()?;
    worktree.ensure_clean()?;
    if attached_branch(&worktree).is_some() {
        return Err(no_temporary_checkout());
    }
    let (record, _) = active_record(&worktree)?;
    let branch = record
        .original
        .strip_prefix(LOCAL_REFS)
        .ok_or_else(no_temporary_checkout)?;
    let commit = worktree.git(&["show-ref", "--verify", "--hash", "--", &record.original])?;
    worktree.protect_config(config, &commit)?;
    switch_to(&worktree, "--no-guess", branch)?;
    // The marker is already inactive once HEAD is attached, even if cleanup fails.
    let _ = fs::remove_file(&worktree.metadata);
    Ok(())
}

fn switch_to(worktree: &Worktree, mode: &str, reference: &str) -> Result<(), WorktreeError> {
    worktree.mutate(&[
        "switch",
        "--no-overwrite-ignore",
        "--no-recurse-submodules",
        mode,
        "--",
        reference,
    ])
}

fn attached_branch(worktree: &Worktree) -> Option<String> {
    worktree.git(&["symbolic-ref", "-q", "HEAD"]).ok()
}

fn active_record(worktree: &Worktree) -> Result<(Record, Selection), WorktreeError> {
    let head = worktree.git(&["rev-parse", "HEAD"])?;
    let record = read_record(&worktree.metadata).ok_or_else(no_temporary_checkout)?;
    let selection = record
        .active(&worktree.dir, &head)
        .ok_or_else(no_temporary_checkout)?
        .clone();
    if head != selection.commit
        && worktree
            .git(&[
                "for-each-ref",
                "--contains",
                &head,
                "--format=%(refname)",
                LOCAL_REFS,
            ])?
            .is_empty()
    {
        return Err(WorktreeError::new(
            "source_detached_commits",
            "save the detached commits on a local branch before switching",
        ));
    }
    Ok((record, selection))
}

fn read_record(path: &Path) -> Option<Record> {
    serde_json::from_slice(&fs::read(path).ok()?).ok()
}

fn no_temporary_checkout() -> WorktreeError {
    WorktreeError::new(
        "source_no_temporary_checkout",
        "no active temporary checkout; switch to a local branch first",
    )
}
