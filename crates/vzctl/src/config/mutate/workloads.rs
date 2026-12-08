//! In-memory mutations of Docker workloads on a docker-role VM
//! (`stack container|compose add|remove`).
use super::super::validation::json_path_key;
use super::super::*;

/// Add container `name` to docker-role VM `vm_name`.
pub(crate) fn add_container(
    environment: &mut Environment,
    vm_name: &str,
    name: &str,
    container: ContainerConfig,
) -> Result<(), Vec<ValidationIssue>> {
    let vm = docker_vm_mut(environment, vm_name)?;
    if vm.containers.contains_key(name) {
        return Err(issue(
            containers_path(vm_name, name),
            format!("container {name:?} already exists on VM {vm_name:?}"),
        ));
    }
    vm.containers.insert(name.to_string(), container);
    Ok(())
}

/// Remove container `name` from VM `vm_name`.
pub(crate) fn remove_container(
    environment: &mut Environment,
    vm_name: &str,
    name: &str,
) -> Result<(), Vec<ValidationIssue>> {
    let vm = docker_vm_mut(environment, vm_name)?;
    if vm.containers.remove(name).is_none() {
        return Err(issue(
            containers_path(vm_name, name),
            format!("container {name:?} not found on VM {vm_name:?}"),
        ));
    }
    Ok(())
}

/// Append a Compose entry to docker-role VM `vm_name`; each file once.
pub(crate) fn add_compose_file(
    environment: &mut Environment,
    vm_name: &str,
    compose: ComposeFile,
) -> Result<(), Vec<ValidationIssue>> {
    let vm = docker_vm_mut(environment, vm_name)?;
    if vm
        .compose_files
        .iter()
        .any(|entry| entry.file() == compose.file())
    {
        return Err(issue(
            compose_path(vm_name),
            format!(
                "compose file {:?} is already listed on VM {vm_name:?}",
                compose.file()
            ),
        ));
    }
    vm.compose_files.push(compose);
    Ok(())
}

/// Remove the Compose entry for `file` from VM `vm_name`.
pub(crate) fn remove_compose_file(
    environment: &mut Environment,
    vm_name: &str,
    file: &str,
) -> Result<(), Vec<ValidationIssue>> {
    let vm = docker_vm_mut(environment, vm_name)?;
    let index = vm
        .compose_files
        .iter()
        .position(|entry| entry.file() == file)
        .ok_or_else(|| {
            issue(
                compose_path(vm_name),
                format!("compose file {file:?} not found on VM {vm_name:?}"),
            )
        })?;
    vm.compose_files.remove(index);
    Ok(())
}

/// The VM, which must exist and carry the docker role.
fn docker_vm_mut<'a>(
    environment: &'a mut Environment,
    vm_name: &str,
) -> Result<&'a mut VmConfig, Vec<ValidationIssue>> {
    let path = json_path_key("$.spec.vms", vm_name);
    let vm = environment
        .spec
        .vms
        .get_mut(vm_name)
        .ok_or_else(|| issue(path.clone(), format!("VM {vm_name:?} does not exist")))?;
    if !vm.roles.iter().any(|role| role == "docker") {
        return Err(issue(
            format!("{path}.roles"),
            format!("VM {vm_name:?} has no docker role"),
        ));
    }
    Ok(vm)
}

fn containers_path(vm_name: &str, name: &str) -> String {
    json_path_key(
        &format!("{}.containers", json_path_key("$.spec.vms", vm_name)),
        name,
    )
}

fn compose_path(vm_name: &str) -> String {
    format!("{}.composeFiles", json_path_key("$.spec.vms", vm_name))
}

fn issue(path: String, message: String) -> Vec<ValidationIssue> {
    vec![ValidationIssue::new(path, message, "semantic")]
}
