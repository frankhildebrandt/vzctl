//! Identity of the host-global default Docker VM `default/docker`.
//!
//! The project name `default` is reserved for it: stacks cannot use it, and
//! the VM attaches to the global default network, so its attachments carry no
//! project.
use crate::exit::{EXIT_INVALID_INPUT, EXIT_OPERATION};
use crate::failure::Failure;
use host::vm_id;
use serde_json::Value;
use settings::Settings;
use std::path::Path;

mod activity;
mod autosize;
pub(super) mod cli;
mod guest;
mod host;
mod lifecycle;
mod lifecycle_cli;
mod maintain;
mod maintenance;
mod memory;
mod parse;
mod ports;
mod relay;
mod serve;
mod settings;
mod shares;
mod sizing;
mod state_file;
mod status;
mod store;
mod system_socket;
mod tunnel;

#[cfg(test)]
mod lifecycle_tests;
#[cfg(test)]
mod maintenance_tests;
#[cfg(test)]
mod sizing_tests;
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

/// Brings the default Docker VM up before `vzctl docker` uses it (created,
/// started and ready) and records the use for idle-stop.
pub(crate) fn ensure_for_use(state_dir: &Path) -> Result<(), Failure> {
    let host = host::SupervisorHost::new(state_dir);
    bring_up(&host, state_dir, lifecycle::Missing::Create).map(drop)
}

/// Both explicit and on-demand starts reserve the VM before inspecting it.
fn bring_up(
    host: &host::SupervisorHost,
    state_dir: &Path,
    missing: lifecycle::Missing,
) -> Result<(lifecycle::Presence, Vec<lifecycle::Step>), Failure> {
    let settings = load_settings(state_dir)?;
    let _usage = settings
        .enabled
        .then(|| activity::begin_use(state_dir))
        .transpose()?;
    let result = lifecycle::bring_up(host, &settings, missing)?;
    record_use(state_dir);
    Ok(result)
}

fn load_settings(state_dir: &Path) -> Result<Settings, Failure> {
    match store::load(state_dir) {
        Ok((settings, _)) => Ok(settings),
        Err(store::StoreError::Invalid(issues)) => Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!(
                "invalid {}: {}",
                store::path(state_dir).display(),
                issues.join("; ")
            ),
        )),
        Err(store::StoreError::Io(message)) => Err(Failure::new(EXIT_OPERATION, message)),
    }
}

/// A failed write only costs idle-stop accuracy, so it warns instead of failing.
fn record_use(state_dir: &Path) {
    if let Err(error) = activity::touch(state_dir) {
        eprintln!("warning: cannot record default Docker VM use: {error}");
    }
}
