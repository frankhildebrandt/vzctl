//! Identity of the host-global default Docker VM `default/docker`.
//!
//! The project name `default` is reserved for it: stacks cannot use it, and
//! the VM attaches to the global default network, so its attachments carry no
//! project.
use serde_json::Value;

pub(super) mod cli;
mod parse;
mod settings;
mod store;
mod units;

#[cfg(test)]
mod tests;

/// Reserved project of the default Docker VM.
pub(crate) const PROJECT: &str = "default";

/// VM key of the default Docker VM inside [`PROJECT`].
pub(crate) const VM: &str = "docker";

/// Whether `project` names the reserved default project.
pub(crate) fn is_default_project(project: &str) -> bool {
    project == PROJECT
}

/// The VM key to use when none was requested: `docker` for the default
/// project, so stray VMs there never make the choice ambiguous.
pub(crate) fn implied_vm_key<'a>(project: &str, requested: Option<&'a str>) -> Option<&'a str> {
    requested.or(is_default_project(project).then_some(VM))
}

/// VMs of a `vm.list` inventory that sit in the reserved project but are not
/// `default/docker`, e.g. from a stack named `default` or an older
/// `vm create --role docker` without `--project`.
pub(crate) fn foreign_vms(inventory: &Value) -> Vec<String> {
    let own = format!("{PROJECT}/{VM}");
    let prefix = format!("{PROJECT}/");
    inventory
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|record| record["vm_id"].as_str())
        .filter(|id| id.starts_with(&prefix) && *id != own)
        .map(str::to_string)
        .collect()
}
