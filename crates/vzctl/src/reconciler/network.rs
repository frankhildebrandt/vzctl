use super::*;
use crate::supervisor_rpc::RpcError;

/// Whether the live network differs from the config in a way a recreate fixes.
/// `mode` is left out: the daemon only offers `shared`.
fn network_changed(actual: &Value, desired: &config::NetworkConfig) -> bool {
    actual["cidr"] != desired.cidr
        || actual["nat_egress"].as_bool().unwrap_or(true) != desired.nat_egress
        || actual["backend"].as_str().unwrap_or("vmnet")
            != match desired.backend {
                config::NetworkBackend::Vmnet => "vmnet",
                config::NetworkBackend::Docker => "docker",
            }
}

fn network_attachments<'a>(snapshot: &'a Value, network: &Value) -> Vec<&'a Value> {
    snapshot["attachments"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|attachment| match attachment["network_id"].as_str() {
            Some(id) => Some(id) == network.get("id").unwrap_or(&network["name"]).as_str(),
            // Old servers had globally unique names. Mixed/ambiguous records
            // are conservatively included so ownership validation fails closed.
            None => attachment["network"] == network["name"],
        })
        .collect()
}

pub(super) fn validate_network_ownership(
    environment: &Environment,
    snapshot: &Value,
) -> Result<(), Failure> {
    for (name, desired) in &environment.spec.networks {
        let desired_cidr = desired
            .cidr
            .parse::<ipnet::Ipv4Net>()
            .map_err(|error| Failure::new(EXIT_INVALID_INPUT, error.to_string()))?;
        for actual in snapshot["networks"].as_array().into_iter().flatten() {
            let owned = actual["name"] == *name && actual["project"] == environment.spec.project;
            if owned {
                if actual["stack"] != stack_id(environment) {
                    return Err(Failure::new(
                        EXIT_INVALID_INPUT,
                        format!(
                        "network {name} belongs to another stack; explicit adoption is required"
                    ),
                    ));
                }
                if network_changed(actual, desired) {
                    for attachment in network_attachments(snapshot, actual) {
                        if attachment["project"] != environment.spec.project
                            || attachment["stack"] != stack_id(environment)
                        {
                            return Err(Failure::new(EXIT_INVALID_INPUT, format!(
                                "network {name} has foreign or unowned attachments; --force cannot detach them"
                            )));
                        }
                    }
                }
                continue;
            }
            if let Some(cidr) = actual["cidr"]
                .as_str()
                .and_then(|c| c.parse::<ipnet::Ipv4Net>().ok())
            {
                if desired_cidr.contains(&cidr.network()) || cidr.contains(&desired_cidr.network())
                {
                    return Err(Failure::new(EXIT_INVALID_INPUT, format!(
                        "network {name} CIDR {} overlaps existing network {}/{} ({cidr}); --force cannot change another owner",
                        desired.cidr, actual["project"].as_str().unwrap_or("<global>"),
                        actual["name"].as_str().unwrap_or("<unknown>")
                    )));
                }
            }
        }
    }
    Ok(())
}

/// Creates missing networks and recreates changed ones. A recreate needs
/// `--force` or a breaking plan action, which was confirmed before any step.
pub(super) fn ensure_networks(
    environment: &Environment,
    force: bool,
    plan: &Plan,
    config_path: &Path,
    socket_path: &Path,
    progress: &mut ProgressReporter,
) -> Result<(), Failure> {
    let snapshot = rpc(socket_path, "net.list", json!({}))?;
    validate_network_ownership(environment, &snapshot)?;
    // Taking the lease and waiting for confirmation can take a while. Check
    // the complete stack again before stopping a VM or changing a network.
    if let Some(pins) = &plan.pins {
        pins.recheck(config_path, &load_config(config_path)?)?;
    }
    let current = snapshot["networks"].as_array().cloned().unwrap_or_default();
    let mut checked_replacements = false;
    for (name, network) in &environment.spec.networks {
        let existing = current
            .iter()
            .find(|item| item["name"] == *name && item["project"] == environment.spec.project);
        if let Some(existing) = existing {
            if network_changed(existing, network) {
                let planned = plan.actions.iter().any(|action| {
                    action.kind == "network" && action.name == *name && action.breaking
                });
                if !force && !planned {
                    return Err(Failure::new(
                        EXIT_INVALID_INPUT,
                        format!("network {name} requires recreate; use --force"),
                    ));
                }
                if !checked_replacements {
                    preflight_replacements(
                        environment,
                        plan,
                        config_path,
                        ReplacementCheck::BeforeImages,
                    )?;
                    checked_replacements = true;
                }
                for attachment in network_attachments(&snapshot, existing) {
                    let vm_id = attachment["vm_id"].as_str().unwrap_or_default();
                    stop_for_network_change(vm_id, socket_path, progress)?;
                    rpc(
                        socket_path,
                        "net.detach",
                        json!({
                            "vm_id": attachment["vm_id"],
                            "network": existing.get("id").unwrap_or(&existing["name"]),
                            "project": environment.spec.project,
                        }),
                    )?;
                }
                rpc(
                    socket_path,
                    "net.delete",
                    json!({
                        "name": existing.get("id").unwrap_or(&existing["name"]),
                        "project": environment.spec.project,
                    }),
                )?;
            } else {
                continue;
            }
        }
        rpc(
            socket_path,
            "net.create",
            json!({
                "name": name,
                "cidr": network.cidr,
                "mode": "shared",
                "nat_egress": network.nat_egress,
                "backend": match network.backend {
                    config::NetworkBackend::Vmnet => "vmnet",
                    config::NetworkBackend::Docker => "docker",
                },
                "labels": {"managed-by": "vzctl"},
                "project": environment.spec.project,
                "stack": stack_id(environment),
            }),
        )?;
    }
    Ok(())
}

pub(super) fn ensure_dns(
    environment: &Environment,
    config_path: &Path,
    socket_path: &Path,
    progress: &mut ProgressReporter,
) -> Result<(), Failure> {
    if environment.spec.dns.host_resolver {
        let path = config::config_path(config_path)
            .to_string_lossy()
            .into_owned();
        let mut args: Vec<String> = [
            "dns",
            "install-resolver",
            "--config",
            &path,
            "--format",
            "json",
        ]
        .into_iter()
        .map(str::to_string)
        .collect();
        // Runtime CIDRs (incl. the default network) scope the reverse resolver
        // files; the elevated child cannot query the user's supervisor itself.
        for cidr in runtime_project_cidrs(socket_path, &environment.spec.project) {
            args.push("--cidr".into());
            args.push(cidr);
        }
        let arg_refs: Vec<&str> = args.iter().map(String::as_str).collect();
        run_self_privileged(&arg_refs, progress).map(|_| ())?;
    } else {
        run_self_privileged(
            &[
                "dns",
                "uninstall-resolver",
                "--project",
                &environment.spec.project,
                "--format",
                "json",
            ],
            progress,
        )
        .map(|_| ())?;
    }
    let resilience = &environment.spec.resilience.network;
    rpc(
        socket_path,
        "resilience.ensure",
        json!({
            "project": environment.spec.project,
            "stack": stack_id(environment),
            "probe_enabled": resilience.egress_probe.enabled,
            "probe_url": resilience.egress_probe.url,
            "restart_vms": resilience.restart_vms_on_stuck_egress,
        }),
    )
    .map(|_| ())
}

/// Active network CIDRs owned by `project` plus unowned (default) networks.
/// Best effort: resolver install still proceeds when the supervisor is down.
pub(super) fn runtime_project_cidrs(socket_path: &Path, project: &str) -> Vec<String> {
    let Ok(snapshot) = rpc(socket_path, "net.list", json!({})) else {
        return Vec::new();
    };
    let mut cidrs: Vec<String> = snapshot["networks"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|network| network["runtime_state"].as_str() == Some("active"))
        .filter(|network| match network["project"].as_str() {
            Some(owner) => owner == project,
            None => true,
        })
        .filter_map(|network| network["cidr"].as_str())
        .map(str::to_string)
        .collect();
    cidrs.sort();
    cidrs.dedup();
    cidrs
}

/// Converges the stack's attachments. Drift is detached first, so an IP move
/// (auto-allocated create → desired static IP) cannot collide.
pub(super) fn ensure_attachments(
    environment: &Environment,
    mode: Mode,
    plan: &Plan,
    socket_path: &Path,
    progress: &mut ProgressReporter,
) -> Result<(), Failure> {
    // Only VMs the confirmed plan deletes or replaces are stopped here. Drift on
    // any other running VM stays an error of the supervisor.
    let mut stop_if_planned = |vm_id: &str| {
        let planned = plan
            .actions
            .iter()
            .any(|action| action.name == vm_id && (action.deletes_vm() || action.replaces_vm()));
        if planned {
            stop_for_network_change(vm_id, socket_path, progress)
        } else {
            Ok(())
        }
    };
    let snapshot = rpc(socket_path, "net.list", json!({}))?;
    let desired = environment
        .spec
        .vms
        .iter()
        .flat_map(|(config_name, vm)| {
            let runtime_id = vm_runtime_id(environment, config_name);
            vm.networks
                .iter()
                .map(move |network| (runtime_id.clone(), network.name.clone(), network.ip.clone()))
        })
        .collect::<BTreeSet<_>>();
    if matches!(mode, Mode::Apply | Mode::Up) {
        for attachment in snapshot["attachments"].as_array().into_iter().flatten() {
            let current = (
                attachment["vm_id"].as_str().unwrap_or_default().to_string(),
                attachment["network"]
                    .as_str()
                    .unwrap_or_default()
                    .to_string(),
                attachment["ip"].as_str().unwrap_or_default().to_string(),
            );
            if attachment["project"] == environment.spec.project
                && attachment["stack"] == stack_id(environment)
                && !desired.contains(&current)
            {
                stop_if_planned(&current.0)?;
                rpc(
                    socket_path,
                    "net.detach",
                    json!({
                        "vm_id": attachment["vm_id"],
                        "network": attachment["network"],
                        "project": environment.spec.project,
                    }),
                )?;
            }
        }
    }
    for (config_name, vm) in &environment.spec.vms {
        let runtime_id = vm_runtime_id(environment, config_name);
        for attachment in &vm.networks {
            let exists = snapshot["attachments"]
                .as_array()
                .into_iter()
                .flatten()
                .any(|item| {
                    item["vm_id"] == runtime_id
                        && item["project"] == environment.spec.project
                        && item["network"] == attachment.name
                        && item["ip"] == attachment.ip
                });
            if !exists {
                stop_if_planned(&runtime_id)?;
                let mut labels = serde_json::Map::new();
                labels.insert("managed-by".into(), json!("vzctl"));
                let is_docker_backend = environment
                    .spec
                    .networks
                    .get(&attachment.name)
                    .is_some_and(|network| network.backend == config::NetworkBackend::Docker);
                if vm.roles.iter().any(|role| role == "docker") && !is_docker_backend {
                    labels.insert("vzctl.dev/dns-services".into(), json!("docker"));
                }
                rpc(
                    socket_path,
                    "net.attach",
                    json!({
                        "vm_id": runtime_id,
                        "network": attachment.name,
                        "ip": attachment.ip,
                        "labels": labels,
                        "project": environment.spec.project,
                        "stack": stack_id(environment),
                    }),
                )?;
            }
        }
    }
    Ok(())
}

pub(super) fn prune_networks(
    environment: &Environment,
    mode: Mode,
    plan: &Plan,
    socket_path: &Path,
) -> Result<(), Failure> {
    if mode != Mode::Apply {
        return Ok(());
    }
    let names = plan
        .actions
        .iter()
        .filter(|action| action.action == "delete" && action.kind == "network")
        .map(|action| action.name.as_str())
        .collect::<BTreeSet<_>>();
    if names.is_empty() {
        return Ok(());
    }
    let snapshot = rpc(socket_path, "net.list", json!({}))?;
    for network in snapshot["networks"].as_array().into_iter().flatten() {
        let name = network["name"].as_str().unwrap_or_default();
        if names.contains(name)
            && network["project"] == environment.spec.project
            && network["stack"] == stack_id(environment)
            && network["labels"]["managed-by"] == "vzctl"
        {
            rpc(
                socket_path,
                "net.delete",
                json!({
                    "name": network.get("id").unwrap_or(&network["name"]),
                    "project": environment.spec.project,
                }),
            )?;
        }
    }
    Ok(())
}

pub(super) fn detach_networks(
    environment: &Environment,
    socket_path: &Path,
) -> Result<(), Failure> {
    let snapshot = rpc(socket_path, "net.list", json!({}))?;
    for attachment in snapshot["attachments"].as_array().into_iter().flatten() {
        if attachment["project"] == environment.spec.project
            && attachment["stack"] == stack_id(environment)
        {
            rpc(
                socket_path,
                "net.detach",
                json!({
                    "vm_id": attachment["vm_id"],
                    "network": attachment["network"],
                    "project": environment.spec.project,
                }),
            )?;
        }
    }
    Ok(())
}

pub(super) fn ensure_ports(environment: &Environment, socket_path: &Path) -> Result<(), Failure> {
    let forwards = config::collect_port_forwards(environment).map_err(|issues| {
        Failure::new(
            EXIT_INVALID_INPUT,
            issues
                .iter()
                .map(|issue| format!("{}: {}", issue.path, issue.message))
                .collect::<Vec<_>>()
                .join("; "),
        )
    })?;
    if forwards.is_empty() {
        rpc(
            socket_path,
            "port.purge",
            json!({
                "project": environment.spec.project,
                "stack": stack_id(environment),
            }),
        )?;
        return Ok(());
    }

    let snapshot = rpc(socket_path, "net.list", json!({}))?;
    let attachments = snapshot["attachments"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    let mut desired = Vec::new();
    for forward in forwards {
        let runtime_id = vm_runtime_id(environment, &forward.vm);
        let guest_ip = attachments
            .iter()
            .find(|item| {
                item["vm_id"] == runtime_id
                    && item["project"] == environment.spec.project
                    && item["stack"] == stack_id(environment)
            })
            .and_then(|item| item["ip"].as_str())
            .ok_or_else(|| {
                Failure::new(
                    EXIT_OPERATION,
                    format!(
                        "port forward {} needs attachment IP for VM {}",
                        forward.source, runtime_id
                    ),
                )
            })?
            .to_string();
        desired.push(json!({
            "bind": forward.bind,
            "host_port": forward.host_port,
            "guest_ip": guest_ip,
            "guest_port": forward.guest_port,
            "vm_id": runtime_id,
            "source": forward.source,
            "project": environment.spec.project,
            "stack": stack_id(environment),
        }));
    }
    rpc(
        socket_path,
        "port.ensure",
        json!({
            "project": environment.spec.project,
            "stack": stack_id(environment),
            "ports": desired,
        }),
    )?;
    Ok(())
}

pub(super) fn purge_dns_records(
    environment: &Environment,
    socket_path: &Path,
) -> Result<(), Failure> {
    let _ = rpc(
        socket_path,
        "dns.records.purge",
        json!({ "project": environment.spec.project }),
    );
    let _ = rpc(
        socket_path,
        "resilience.remove",
        json!({ "project": environment.spec.project }),
    );
    Ok(())
}

pub(super) fn purge_ports(environment: &Environment, socket_path: &Path) -> Result<(), Failure> {
    rpc(
        socket_path,
        "port.purge",
        json!({
            "project": environment.spec.project,
            "stack": stack_id(environment),
        }),
    )
    .map(|_| ())
}

/// Whether routers still enforce policies or routes the plan has just removed.
fn routers_need_clearing(environment: &Environment, plan: &Plan) -> bool {
    let removed = plan.actions.iter().any(|action| {
        action.action == "delete" && matches!(action.kind.as_str(), "policy" | "route")
    });
    let mut routers = environment
        .spec
        .vms
        .values()
        .filter(|vm| vm.roles.iter().any(|role| role == "router"))
        .peekable();
    removed && routers.peek().is_some() && routers.all(|vm| vm.networks.len() >= 2)
}

pub(super) fn apply_routes(
    environment: &Environment,
    plan: &Plan,
    socket_path: &Path,
) -> Result<(), Failure> {
    if environment.spec.routes.is_empty()
        && environment.spec.policies.is_empty()
        && !routers_need_clearing(environment, plan)
    {
        return Ok(());
    }
    // Fresh clones may still be on the sealed agent unit (no_new_privs) until
    // cloud-final runs daemon-reload + restart from append_agent_privilege_files.
    // Docker-role VMs install packages in cloud-config first, so cloud-final can
    // lag several minutes behind helper/agent readiness.
    let has_docker = environment
        .spec
        .vms
        .values()
        .any(|vm| vm.roles.iter().any(|role| role == "docker"));
    let budget = if has_docker { 600 } else { 180 };
    let deadline = Instant::now() + Duration::from_secs(budget);
    loop {
        match rpc_call(
            socket_path,
            "route.apply",
            json!({
                "project": environment.spec.project,
                "router": null,
                "policies": environment.spec.policies,
                "routes": environment.spec.routes,
            }),
        ) {
            Ok(_) => return Ok(()),
            Err(error) => {
                if !route_apply_retryable(&error) || Instant::now() >= deadline {
                    return Err(rpc_failure(error));
                }
                std::thread::sleep(Duration::from_secs(5));
            }
        }
    }
}

/// Router guests report these while cloud-final is still restarting the
/// agent; remote messages carry no structured code, so match them on the
/// remote error only. A reset local connection is retried by kind.
const ROUTE_APPLY_RETRY_MARKERS: &[&str] = &[
    "no new privileges",
    "guest agent unavailable",
    "Connection reset",
    "is not running",
];

fn route_apply_retryable(error: &RpcError) -> bool {
    if error.io_kind() == Some(std::io::ErrorKind::ConnectionReset) {
        return true;
    }
    error
        .remote()
        .and_then(|remote| remote.message.as_deref())
        .is_some_and(|message| {
            ROUTE_APPLY_RETRY_MARKERS
                .iter()
                .any(|marker| message.contains(marker))
        })
}
