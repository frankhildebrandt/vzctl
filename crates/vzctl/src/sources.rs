//! Git sources of a stack (`spec.sources`): locate checkouts, report their
//! state against the upstream, fetch and fast-forward. The supervisor drives
//! these through `vzctl stack sources …`; the CLI lives in `stack::sources`.
mod checkout;
mod git;
mod hooks;
mod inspect;
mod lock;
mod process;
mod recovery;
mod sync;
mod temporary;
mod update;
mod worktree;

#[cfg(test)]
mod tests;

pub(crate) use checkout::{locate, Checkout};
pub(crate) use hooks::{declared as declared_hooks, hooks_hash};
pub(crate) use inspect::{inspect, SourceStatus};
pub(crate) use lock::locked_commit;
pub(crate) use sync::{fetch, pull, PullOutcome, PullResult};
pub(crate) use temporary::{return_to_branch, switch};
pub(crate) use update::{update, UpdateRequest, UpdateResult};
pub(crate) use worktree::{branches, reset, WorktreeError};

use crate::config::Environment;
use std::path::Path;

/// All declared sources of a validated environment.
pub(crate) fn checkouts(
    environment: &Environment,
    config_dir: &Path,
    state_dir: &Path,
) -> Vec<Checkout> {
    environment
        .spec
        .sources
        .iter()
        .map(|(name, source)| {
            locate(
                name,
                source,
                config_dir,
                state_dir,
                &environment.spec.project,
            )
        })
        .collect()
}
