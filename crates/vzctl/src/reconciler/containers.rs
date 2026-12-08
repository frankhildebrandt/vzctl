//! Apply steps of the docker role: SSH context, workloads (remove, build,
//! ensure) and their DNS records.
use super::*;

pub(super) fn ensure_docker_context(environment: &Environment) -> Result<(), Failure> {
    let has_docker = environment
        .spec
        .vms
        .values()
        .any(|vm| vm.roles.iter().any(|role| role == "docker"));
    if !has_docker {
        return Ok(());
    }
    crate::docker::ensure_context(&environment.spec.project, &crate::state_dir(), None)
        .map_err(|error| Failure::new(EXIT_OPERATION, format!("docker context: {error}")))?;
    Ok(())
}

/// Apply step `ensure_containers`: remove workloads the plan deletes, then
/// ensure every docker-role VM's Compose projects and containers and publish
/// their DNS records.
pub(super) fn ensure_containers(
    environment: &Environment,
    plan: &Plan,
    config_path: &Path,
    socket_path: &Path,
    progress: &mut ProgressReporter,
) -> Result<(), Failure> {
    let config_dir = config::config_path(config_path)
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_else(|| PathBuf::from("."));
    let state_dir = crate::state_dir();
    remove_workloads(environment, plan, &state_dir, progress)?;
    let mut dns_records = Vec::new();
    for (vm_key, vm) in docker_vms(environment) {
        if vm.compose_files.is_empty() && vm.containers.is_empty() {
            continue;
        }
        let target = docker_vm(environment, &state_dir, vm_key);
        crate::docker::ensure_vm_containers(
            &target,
            &config_dir,
            &vm.compose_files,
            &vm.containers,
            &environment.spec.service_claims,
            &mut |line| progress.log(line),
        )
        .map_err(|error| {
            Failure::new(
                EXIT_OPERATION,
                format!("ensure containers on VM {vm_key}: {error}"),
            )
        })?;
        dns_records.extend(container_dns_records(
            environment,
            &target,
            vm,
            socket_path,
        )?);
    }
    rpc(
        socket_path,
        "dns.records.ensure",
        json!({
            "project": environment.spec.project,
            "records": dns_records,
        }),
    )?;
    Ok(())
}

fn docker_vms(environment: &Environment) -> impl Iterator<Item = (&String, &VmConfig)> {
    environment
        .spec
        .vms
        .iter()
        .filter(|(_, vm)| vm.roles.iter().any(|role| role == "docker"))
}

fn docker_vm<'a>(
    environment: &'a Environment,
    state_dir: &'a Path,
    vm_key: &'a str,
) -> crate::docker::DockerVm<'a> {
    crate::docker::DockerVm {
        project: &environment.spec.project,
        state_dir,
        vm_key,
    }
}

/// Remove containers and Compose projects the plan deletes. Workloads of a
/// VM that is gone or lost the docker role go away with it.
fn remove_workloads(
    environment: &Environment,
    plan: &Plan,
    state_dir: &Path,
    progress: &mut ProgressReporter,
) -> Result<(), Failure> {
    let mut removals = BTreeMap::<&str, (Vec<String>, Vec<String>)>::new();
    for action in plan
        .actions
        .iter()
        .filter(|action| action.action == "delete" && is_workload(&action.kind))
    {
        let Some((vm_key, name)) = action.name.split_once('/') else {
            continue;
        };
        let entry = removals.entry(vm_key).or_default();
        if action.kind == CONTAINER_KIND {
            entry.0.push(name.to_string());
        } else {
            entry.1.push(name.to_string());
        }
    }
    for (vm_key, (containers, projects)) in removals {
        if !docker_vms(environment).any(|(key, _)| key == vm_key) {
            progress.log(format!(
                "docker VM {vm_key} is no longer declared; its workloads go with it"
            ));
            continue;
        }
        crate::docker::remove_vm_workloads(
            &docker_vm(environment, state_dir, vm_key),
            &containers,
            &projects,
            &mut |line| progress.log(line),
        )
        .map_err(|error| {
            Failure::new(
                EXIT_OPERATION,
                format!("remove workloads on VM {vm_key}: {error}"),
            )
        })?;
    }
    Ok(())
}

/// DNS records of the VM's running stack containers inside its
/// `backend: docker` network, served on its primary vmnet listener.
fn container_dns_records(
    environment: &Environment,
    target: &crate::docker::DockerVm,
    vm: &VmConfig,
    socket_path: &Path,
) -> Result<Vec<Value>, Failure> {
    let vm_key = target.vm_key;
    let docker_attachment = vm
        .networks
        .iter()
        .find(|attachment| {
            environment
                .spec
                .networks
                .get(&attachment.name)
                .is_some_and(|network| network.backend == crate::config::NetworkBackend::Docker)
        })
        .ok_or_else(|| {
            Failure::new(
                EXIT_OPERATION,
                format!("docker VM {vm_key} has no backend: docker network"),
            )
        })?;
    let primary = vm
        .networks
        .iter()
        .find(|attachment| {
            environment
                .spec
                .networks
                .get(&attachment.name)
                .is_some_and(|network| network.backend != crate::config::NetworkBackend::Docker)
        })
        .ok_or_else(|| {
            Failure::new(
                EXIT_OPERATION,
                format!("docker VM {vm_key} has no primary vmnet network"),
            )
        })?;
    let docker_cidr = environment.spec.networks[&docker_attachment.name]
        .cidr
        .parse::<ipnet::Ipv4Net>()
        .map_err(|error| Failure::new(EXIT_OPERATION, format!("docker DNS CIDR: {error}")))?;
    let networks = rpc(socket_path, "net.list", json!({}))?;
    let listener = networks["networks"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|network| {
            network["name"] == primary.name && network["project"] == environment.spec.project
        })
        .ok_or_else(|| Failure::new(EXIT_OPERATION, "Docker DNS listener network missing"))?;
    let listener_id = listener.get("id").unwrap_or(&listener["name"]);
    let discovered =
        crate::docker::collect_vm_container_dns(target, &vm.compose_files, docker_cidr)
            .map_err(|error| Failure::new(EXIT_OPERATION, format!("container DNS: {error}")))?;
    Ok(discovered
        .into_iter()
        .map(|record| {
            json!({
                "name": record.name,
                "network": docker_attachment.name,
                "listener_network": listener_id,
                "stack": environment.spec.project,
                "project": environment.spec.project,
                "ip": record.ip.to_string(),
            })
        })
        .collect())
}

pub(super) fn purge_docker_context(environment: &Environment) -> Result<(), Failure> {
    let has_docker = environment
        .spec
        .vms
        .values()
        .any(|vm| vm.roles.iter().any(|role| role == "docker"));
    if !has_docker {
        return Ok(());
    }
    let _ = crate::docker::remove_context(&environment.spec.project);
    Ok(())
}
