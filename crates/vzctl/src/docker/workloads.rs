//! Docker workloads of one docker-role VM: bring its Compose projects and
//! declared containers up, and remove the ones the stack plan deletes.
use super::bindings;
use super::compose::{compose_down, ensure_compose_file};
use super::containers::{ensure_container, remove_container, EnsureOutcome, RemoveOutcome};
use super::context::{docker_session, project_docker_dir};
use crate::config::{ComposeFile, ContainerConfig};
use crate::controllers::ClaimConfig;
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

/// The docker-role VM a workload operation runs against.
pub(crate) struct DockerVm<'a> {
    pub(crate) project: &'a str,
    pub(crate) state_dir: &'a Path,
    pub(crate) vm_key: &'a str,
}

/// Ensure the VM's Compose projects and declared containers (ensure-only;
/// removals come from [`remove_vm_workloads`]). `log` receives one line per
/// change.
pub(crate) fn ensure_vm_containers(
    vm: &DockerVm,
    config_dir: &Path,
    compose_files: &[ComposeFile],
    containers: &BTreeMap<String, ContainerConfig>,
    claims: &BTreeMap<String, ClaimConfig>,
    log: &mut dyn FnMut(String),
) -> Result<(), String> {
    if compose_files.is_empty() && containers.is_empty() {
        return Ok(());
    }
    let vm_key = vm.vm_key;
    let bindings = bindings::for_vm(vm_key, claims);
    check_binding_consumers(vm_key, config_dir, compose_files, containers, &bindings)?;
    let session = docker_session(vm.project, vm.state_dir, vm_key)?;
    let override_dir = project_docker_dir(vm.state_dir, vm.project).join("compose-bindings");
    for compose in compose_files {
        log(format!(
            "compose up {vm_key}/{}",
            compose.project_name(vm_key)
        ));
        ensure_compose_file(
            &session,
            config_dir,
            vm_key,
            compose,
            &bindings,
            &override_dir,
        )?;
    }
    for (name, container) in containers {
        if container.build.is_some() {
            log(format!("build {}", container.image_ref(vm_key, name)));
        }
        let outcome = ensure_container(
            &session,
            config_dir,
            vm_key,
            name,
            container,
            bindings.get(name).map_or(&[], Vec::as_slice),
        )?;
        if let Some(verb) = ensure_verb(&outcome) {
            log(format!("container {vm_key}/{name} {verb}"));
        }
    }
    Ok(())
}

/// Remove declared containers and Compose projects that left the config.
/// Containers this VM does not manage stay in place; volumes always survive.
pub(crate) fn remove_vm_workloads(
    vm: &DockerVm,
    containers: &[String],
    compose_projects: &[String],
    log: &mut dyn FnMut(String),
) -> Result<(), String> {
    if containers.is_empty() && compose_projects.is_empty() {
        return Ok(());
    }
    let vm_key = vm.vm_key;
    let session = docker_session(vm.project, vm.state_dir, vm_key)?;
    for project in compose_projects {
        compose_down(&session, project)?;
        log(format!("compose down {vm_key}/{project}"));
    }
    for name in containers {
        let line = match remove_container(&session, vm_key, name)? {
            RemoveOutcome::Removed => "removed",
            RemoveOutcome::Missing => "already gone",
            RemoveOutcome::Foreign => "left in place (not managed by this VM)",
        };
        log(format!("container {vm_key}/{name} {line}"));
    }
    Ok(())
}

/// Every binding consumer must name a declared container or Compose service.
fn check_binding_consumers(
    vm_key: &str,
    config_dir: &Path,
    compose_files: &[ComposeFile],
    containers: &BTreeMap<String, ContainerConfig>,
    bindings: &bindings::ContainerBindings,
) -> Result<(), String> {
    if bindings.is_empty() {
        return Ok(());
    }
    let mut known = containers.keys().cloned().collect::<BTreeSet<_>>();
    for compose in compose_files {
        known.extend(bindings::compose_services(
            &config_dir.join(compose.file()),
        )?);
    }
    match bindings.keys().find(|container| !known.contains(*container)) {
        Some(container) => Err(format!(
            "binding consumer {vm_key}/{container} does not name a declared container or Compose service"
        )),
        None => Ok(()),
    }
}

fn ensure_verb(outcome: &EnsureOutcome) -> Option<&'static str> {
    match outcome {
        EnsureOutcome::Unchanged => None,
        EnsureOutcome::Started => Some("started"),
        EnsureOutcome::Created => Some("created"),
        EnsureOutcome::Recreated => Some("recreated"),
    }
}
