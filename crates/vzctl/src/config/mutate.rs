//! Scaffolding and in-memory mutations (`stack init`, `stack … add|remove`).
//! Persisting goes through [`super::writer`].
use super::validation::json_path_key;
use super::*;
use ipnet::Ipv4Net;
use std::collections::{BTreeMap, BTreeSet};
use std::net::Ipv4Addr;

mod workloads;
pub(crate) use workloads::{
    add_compose_file, add_container, remove_compose_file, remove_container,
};

/// Normalize a project name like the UI scaffold (lowercase, safe chars, max 63).
pub(crate) fn normalize_project_name(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let mut normalized = trimmed.to_ascii_lowercase();
    normalized = normalized
        .chars()
        .map(|character| {
            if character.is_ascii_alphanumeric() || matches!(character, '.' | '_' | '-') {
                character
            } else {
                '-'
            }
        })
        .collect();
    while normalized.starts_with('-') {
        normalized.remove(0);
    }
    while normalized.ends_with('-') {
        normalized.pop();
    }
    if normalized.len() > 63 {
        normalized.truncate(63);
        while normalized.ends_with('-') {
            normalized.pop();
        }
    }
    if normalized.is_empty() {
        return None;
    }
    let first = normalized.chars().next().unwrap();
    if !first.is_ascii_alphanumeric() {
        return None;
    }
    if !normalized
        .chars()
        .all(|character| character.is_ascii_alphanumeric() || matches!(character, '.' | '_' | '-'))
    {
        return None;
    }
    Some(normalized)
}

pub(crate) fn scaffold_environment(name: &str, cidr: &str) -> Result<Environment, String> {
    let name = normalize_project_name(name).ok_or("invalid or empty project name")?;
    if cidr.parse::<Ipv4Net>().is_err() {
        return Err(format!("invalid CIDR: {cidr}"));
    }
    Ok(Environment {
        api_version: ConfigApiVersion::HypernetworkV1,
        kind: ConfigKind::Environment,
        metadata: Metadata { name: name.clone() },
        spec: Spec {
            project: name.clone(),
            domain: format!("{name}.vz.test"),
            dns: DnsConfig {
                enabled: true,
                host_resolver: true,
                host_listen: "127.0.0.1:15353".to_string(),
                forward: DnsForward {
                    enabled: true,
                    upstream: "system".to_string(),
                },
            },
            hosts: Vec::new(),
            resilience: ResilienceConfig {
                network: NetworkResilienceConfig::default(),
            },
            images: BTreeMap::from([(
                "ubuntu-base".to_string(),
                ImageConfig {
                    from: "ubuntu-latest".to_string(),
                    role: ImageRole::Base,
                    tag: Some("v1".to_string()),
                },
            )]),
            networks: BTreeMap::from([(
                "lan".to_string(),
                NetworkConfig {
                    cidr: cidr.to_string(),
                    mode: NetworkMode::Shared,
                    dhcp: false,
                    nat_egress: true,
                    backend: NetworkBackend::Vmnet,
                    span: NetworkSpan::Local,
                },
            )]),
            routes: Vec::new(),
            policies: Vec::new(),
            ports: Vec::new(),
            volumes: BTreeMap::new(),
            sources: BTreeMap::new(),
            certs: None,
            ingress: None,
            oidc: None,
            observability: ObservabilityConfig::default(),
            kubernetes: crate::kubernetes::KubernetesConfig::default(),
            service_providers: BTreeMap::new(),
            service_claims: BTreeMap::new(),
            vms: BTreeMap::new(),
        },
    })
}

pub(crate) fn next_free_ip(
    environment: &Environment,
    network_name: &str,
) -> Result<String, String> {
    let network = environment
        .spec
        .networks
        .get(network_name)
        .ok_or_else(|| format!("unknown network {network_name:?}"))?;
    let cidr = network
        .cidr
        .parse::<Ipv4Net>()
        .map_err(|error| format!("invalid CIDR {}: {error}", network.cidr))?;
    let mut used = BTreeSet::new();
    for vm in environment.spec.vms.values() {
        for attachment in &vm.networks {
            if attachment.name == network_name {
                if let Ok(ip) = attachment.ip.parse::<Ipv4Addr>() {
                    used.insert(ip);
                }
            }
        }
    }
    if network.backend == NetworkBackend::Docker {
        let ip = offset_ip(cidr, 2)?;
        if used.contains(&ip) {
            return Err(format!(
                "docker network {network_name:?} already has owner at {ip}"
            ));
        }
        return Ok(ip.to_string());
    }
    for offset in 10..254 {
        let ip = offset_ip(cidr, offset)?;
        if cidr.contains(&ip) && !crate::network::is_host_reserved(cidr, ip) && !used.contains(&ip)
        {
            return Ok(ip.to_string());
        }
    }
    Err(format!("no free IP on network {network_name:?}"))
}

fn offset_ip(cidr: Ipv4Net, offset: u32) -> Result<Ipv4Addr, String> {
    let network = u32::from(cidr.network());
    let broadcast = u32::from(cidr.broadcast());
    let candidate = network + offset;
    if candidate > broadcast {
        return Err(format!("host offset {offset} out of range for {cidr}"));
    }
    Ok(Ipv4Addr::from(candidate))
}

pub(crate) struct AddVmOptions {
    pub(crate) from_image: String,
    pub(crate) network: Option<String>,
    pub(crate) ip: Option<String>,
    pub(crate) disk: String,
    pub(crate) cpus: Option<u32>,
    pub(crate) memory: Option<String>,
    pub(crate) graphics: bool,
    pub(crate) roles: Vec<String>,
    pub(crate) cloud_init: Option<String>,
    pub(crate) host: Option<String>,
}

/// Resolve a VM `from` reference: image config key or pull alias (`spec.images.*.from`).
pub(crate) fn resolve_image_key(
    environment: &Environment,
    reference: &str,
) -> Result<String, String> {
    if environment.spec.images.contains_key(reference) {
        return Ok(reference.to_string());
    }
    let matches = environment
        .spec
        .images
        .iter()
        .filter(|(_, image)| image.from == reference)
        .map(|(key, _)| key.clone())
        .collect::<Vec<_>>();
    match matches.len() {
        0 => {
            let available = environment
                .spec
                .images
                .iter()
                .map(|(key, image)| format!("{key} (from {alias})", alias = image.from))
                .collect::<Vec<_>>()
                .join(", ");
            Err(format!(
                "unknown image {reference:?}; available: {available}"
            ))
        }
        1 => Ok(matches[0].clone()),
        _ => Err(format!(
            "image alias {reference:?} is ambiguous; use one of: {}",
            matches.join(", ")
        )),
    }
}

pub(crate) fn add_vm(
    environment: &mut Environment,
    name: &str,
    options: &AddVmOptions,
) -> Result<(), Vec<ValidationIssue>> {
    if environment.spec.vms.contains_key(name) {
        return Err(vec![ValidationIssue::new(
            json_path_key("$.spec.vms", name),
            format!("VM {name:?} already exists"),
            "semantic",
        )]);
    }
    let from_image = resolve_image_key(environment, &options.from_image)
        .map_err(|message| vec![ValidationIssue::new("$.spec.images", message, "semantic")])?;
    let network_name = if let Some(name) = options.network.clone() {
        name
    } else {
        environment
            .spec
            .networks
            .keys()
            .next()
            .cloned()
            .ok_or_else(|| {
                vec![ValidationIssue::new(
                    "$.spec.networks",
                    "no networks defined; add a network first",
                    "semantic",
                )]
            })?
    };
    if !environment.spec.networks.contains_key(&network_name) {
        return Err(vec![ValidationIssue::new(
            "$.spec.networks",
            format!("unknown network {network_name:?}"),
            "semantic",
        )]);
    }
    let ip = match &options.ip {
        Some(ip) => ip.clone(),
        None => next_free_ip(environment, &network_name).map_err(|message| {
            vec![ValidationIssue::new(
                json_path_key("$.spec.vms", name),
                message,
                "semantic",
            )]
        })?,
    };
    // In a shared stack a new VM belongs to the Mac it is added on.
    let host = match &options.host {
        None if !environment.spec.hosts.is_empty() => {
            crate::cluster::host_name(&crate::state_dir()).map_err(|failure| {
                vec![ValidationIssue::new("$.spec.hosts", failure.message, "io")]
            })?
        }
        host => host.clone(),
    };
    environment.spec.vms.insert(
        name.to_string(),
        VmConfig {
            from: from_image,
            host,
            clone: CloneMode::Linked,
            disk: options.disk.clone(),
            cpus: options.cpus,
            memory: options.memory.clone(),
            graphics: options.graphics,
            networks: vec![VmNetwork {
                name: network_name,
                ip,
            }],
            cloud_init: options.cloud_init.clone(),
            depends_on: Vec::new(),
            roles: options.roles.clone(),
            requires: Vec::new(),
            ports: Vec::new(),
            mounts: Vec::new(),
            compose_files: Vec::new(),
            containers: BTreeMap::new(),
            logs: None,
        },
    );
    Ok(())
}

pub(crate) fn remove_vm(
    environment: &mut Environment,
    name: &str,
) -> Result<(), Vec<ValidationIssue>> {
    if environment.spec.vms.remove(name).is_none() {
        return Err(vec![ValidationIssue::new(
            json_path_key("$.spec.vms", name),
            format!("VM {name:?} does not exist"),
            "semantic",
        )]);
    }
    Ok(())
}

pub(crate) struct AddNetworkOptions {
    pub(crate) cidr: String,
    pub(crate) mode: NetworkMode,
    pub(crate) backend: NetworkBackend,
    pub(crate) nat_egress: bool,
}

pub(crate) fn add_network(
    environment: &mut Environment,
    name: &str,
    options: &AddNetworkOptions,
) -> Result<(), Vec<ValidationIssue>> {
    if environment.spec.networks.contains_key(name) {
        return Err(vec![ValidationIssue::new(
            json_path_key("$.spec.networks", name),
            format!("network {name:?} already exists"),
            "semantic",
        )]);
    }
    environment.spec.networks.insert(
        name.to_string(),
        NetworkConfig {
            cidr: options.cidr.clone(),
            mode: options.mode,
            dhcp: false,
            nat_egress: options.nat_egress,
            backend: options.backend,
            span: NetworkSpan::Local,
        },
    );
    Ok(())
}

pub(crate) fn remove_network(
    environment: &mut Environment,
    name: &str,
) -> Result<(), Vec<ValidationIssue>> {
    if environment.spec.networks.remove(name).is_none() {
        return Err(vec![ValidationIssue::new(
            json_path_key("$.spec.networks", name),
            format!("network {name:?} does not exist"),
            "semantic",
        )]);
    }
    Ok(())
}

pub(crate) fn add_volume(
    environment: &mut Environment,
    name: &str,
    path: &str,
) -> Result<(), Vec<ValidationIssue>> {
    if environment.spec.volumes.contains_key(name) {
        return Err(vec![ValidationIssue::new(
            json_path_key("$.spec.volumes", name),
            format!("volume {name:?} already exists"),
            "semantic",
        )]);
    }
    environment
        .spec
        .volumes
        .insert(name.to_string(), path.to_string());
    Ok(())
}

pub(crate) fn remove_volume(
    environment: &mut Environment,
    name: &str,
) -> Result<(), Vec<ValidationIssue>> {
    if environment.spec.volumes.remove(name).is_none() {
        return Err(vec![ValidationIssue::new(
            json_path_key("$.spec.volumes", name),
            format!("volume {name:?} does not exist"),
            "semantic",
        )]);
    }
    Ok(())
}

pub(crate) fn add_mount(
    environment: &mut Environment,
    vm_name: &str,
    source: &str,
    target: &str,
    read_only: bool,
) -> Result<(), Vec<ValidationIssue>> {
    let vm = environment.spec.vms.get_mut(vm_name).ok_or_else(|| {
        vec![ValidationIssue::new(
            json_path_key("$.spec.vms", vm_name),
            format!("VM {vm_name:?} does not exist"),
            "semantic",
        )]
    })?;
    if !environment.spec.volumes.contains_key(source) {
        return Err(vec![ValidationIssue::new(
            json_path_key("$.spec.volumes", source),
            format!("unknown volume {source:?}"),
            "semantic",
        )]);
    }
    if vm.mounts.iter().any(|mount| mount.target == target) {
        return Err(vec![ValidationIssue::new(
            json_path_key("$.spec.vms", vm_name),
            format!("mount target {target:?} already exists on VM {vm_name:?}"),
            "semantic",
        )]);
    }
    vm.mounts.push(VmMount {
        source: source.to_string(),
        target: target.to_string(),
        read_only,
    });
    Ok(())
}

pub(crate) fn remove_mount(
    environment: &mut Environment,
    vm_name: &str,
    target: &str,
) -> Result<(), Vec<ValidationIssue>> {
    let vm = environment.spec.vms.get_mut(vm_name).ok_or_else(|| {
        vec![ValidationIssue::new(
            json_path_key("$.spec.vms", vm_name),
            format!("VM {vm_name:?} does not exist"),
            "semantic",
        )]
    })?;
    let index = vm
        .mounts
        .iter()
        .position(|mount| mount.target == target)
        .ok_or_else(|| {
            vec![ValidationIssue::new(
                json_path_key("$.spec.vms", vm_name),
                format!("mount target {target:?} not found on VM {vm_name:?}"),
                "semantic",
            )]
        })?;
    vm.mounts.remove(index);
    Ok(())
}
