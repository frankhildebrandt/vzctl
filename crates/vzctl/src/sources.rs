//! Git sources of a stack (`spec.sources`): locate checkouts, report their
//! state against the upstream, fetch and fast-forward. The supervisor drives
//! these through `vzctl stack sources …`; the CLI lives in `stack::sources`.
mod checkout;
mod git;
mod hooks;
mod inspect;
mod process;
mod sync;
mod update;

#[cfg(test)]
mod tests;

pub(crate) use checkout::{locate, Checkout};
pub(crate) use hooks::{declared as declared_hooks, hooks_hash};
pub(crate) use inspect::{inspect, SourceStatus};
pub(crate) use sync::{fetch, pull, PullOutcome, PullResult};
pub(crate) use update::{update, UpdateRequest, UpdateResult};

use crate::config::Environment;
use std::path::Path;

/// All declared sources of a validated environment, optionally filtered by name.
/// Unknown names are returned as `Err` so callers can reject typos.
pub(crate) fn checkouts(
    environment: &Environment,
    config_dir: &Path,
    state_dir: &Path,
    names: &[String],
) -> Result<Vec<Checkout>, String> {
    let sources = &environment.spec.sources;
    if let Some(unknown) = names.iter().find(|name| !sources.contains_key(*name)) {
        return Err(format!("unknown source: {unknown}"));
    }
    Ok(sources
        .iter()
        .filter(|(name, _)| names.is_empty() || names.contains(name))
        .map(|(name, source)| {
            locate(
                name,
                source,
                config_dir,
                state_dir,
                &environment.spec.project,
            )
        })
        .collect())
}
