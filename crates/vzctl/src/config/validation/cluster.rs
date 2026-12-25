//! Rules for stacks shared by several Macs (`spec.hosts`).
use super::*;
use crate::cluster::{needs_span, MAX_HOSTS};

/// Smallest `span: cluster` network: Mac addresses `.3`–`.9`, router, guests,
/// ingress and gateway.
const MAX_CLUSTER_PREFIX: u8 = 28;

pub(super) fn validate_cluster(environment: &Environment, issues: &mut Vec<ValidationIssue>) {
    let spec = &environment.spec;
    let mut push = |path: String, message: String| {
        issues.push(ValidationIssue::new(path, message, "semantic"));
    };
    let mut hosts = BTreeSet::new();
    for (index, host) in spec.hosts.iter().enumerate() {
        if !hosts.insert(host.as_str()) {
            push(
                format!("$.spec.hosts[{index}]"),
                format!("duplicate host {host:?}"),
            );
        }
    }
    for (name, vm) in &spec.vms {
        let path = format!("{}.host", json_path_key("$.spec.vms", name));
        match vm.host.as_deref() {
            Some(_) if hosts.is_empty() => push(path, "host requires spec.hosts".into()),
            None if !hosts.is_empty() => push(
                path,
                format!("with spec.hosts every VM needs a host; {name:?} would run on every Mac"),
            ),
            Some(host) if !hosts.contains(host) => {
                push(path, format!("host {host:?} is not in spec.hosts"));
            }
            _ => {}
        }
    }
    for (name, network) in &spec.networks {
        validate_span(environment, name, network, &mut push);
    }
    if hosts.len() > 1 {
        // Each Mac would run its own copy with its own keys and data.
        let unsupported = [
            ("oidc", spec.oidc.as_ref().is_some_and(|oidc| oidc.enabled)),
            ("kubernetes.clusters", !spec.kubernetes.clusters.is_empty()),
            ("serviceProviders", !spec.service_providers.is_empty()),
            ("serviceClaims", !spec.service_claims.is_empty()),
        ];
        for (field, _) in unsupported.into_iter().filter(|(_, used)| *used) {
            push(
                format!("$.spec.{field}"),
                format!("{field} is not supported yet in a stack with several spec.hosts"),
            );
        }
    }
}

fn validate_span(
    environment: &Environment,
    name: &str,
    network: &NetworkConfig,
    push: &mut impl FnMut(String, String),
) {
    let spec = &environment.spec;
    let base = json_path_key("$.spec.networks", name);
    let members = || {
        spec.vms.iter().flat_map(|(vm_name, vm)| {
            vm.networks
                .iter()
                .enumerate()
                .filter(|(_, attachment)| attachment.name == name)
                .map(move |(index, attachment)| (vm_name, vm, index, attachment))
        })
    };
    let hosts = members()
        .filter_map(|(_, vm, _, _)| vm.host.as_deref())
        .collect::<BTreeSet<_>>();
    if needs_span(network.backend, network.span, hosts.len()) {
        push(
            format!("{base}.span"),
            format!("network {name:?} has VMs on several Macs and needs span: cluster"),
        );
    }
    if network.span == NetworkSpan::Local {
        return;
    }
    if spec.hosts.is_empty() {
        push(
            format!("{base}.span"),
            "span: cluster requires spec.hosts".into(),
        );
    }
    if network.backend == NetworkBackend::Docker {
        push(
            format!("{base}.span"),
            "backend docker networks belong to one VM and cannot use span: cluster".into(),
        );
        return;
    }
    let Ok(cidr) = network.cidr.parse::<Ipv4Net>() else {
        return; // Reported by the CIDR check.
    };
    if cidr.prefix_len() > MAX_CLUSTER_PREFIX {
        push(
            format!("{base}.cidr"),
            format!("span: cluster needs /{MAX_CLUSTER_PREFIX} or larger"),
        );
    }
    let macs = 3..3 + MAX_HOSTS;
    for (vm_name, _, index, attachment) in members() {
        let reserved = attachment
            .ip
            .parse::<Ipv4Addr>()
            .is_ok_and(|ip| cidr.contains(&ip) && macs.contains(&host_offset(cidr.trunc(), ip)));
        if reserved {
            push(
                format!(
                    "{}.networks[{index}].ip",
                    json_path_key("$.spec.vms", vm_name)
                ),
                format!(
                    "IP {} is reserved for the Macs of the cluster (.3-.9) in network {name:?}",
                    attachment.ip
                ),
            );
        }
    }
}

/// Volumes only VMs on other Macs mount; their paths need not exist here.
/// Apply checks the path again on the Mac that uses it.
pub(super) fn volumes_elsewhere(environment: &Environment) -> BTreeSet<String> {
    let spec = &environment.spec;
    let Ok(ownership) = crate::cluster::ownership(environment, &crate::state_dir()) else {
        return BTreeSet::new();
    };
    let mounted = |vms: &mut dyn Iterator<Item = &String>| {
        vms.filter_map(|name| spec.vms.get(name))
            .flat_map(|vm| vm.mounts.iter().map(|mount| mount.source.clone()))
            .collect::<BTreeSet<_>>()
    };
    let here = mounted(&mut ownership.local.iter());
    mounted(&mut ownership.remote.keys())
        .difference(&here)
        .cloned()
        .collect()
}
