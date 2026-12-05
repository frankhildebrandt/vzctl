//! Validation of `hypernetwork.config.yaml`: JSON-schema check, then
//! semantic reference/name/port checks, plus read-only queries over a
//! validated [`Environment`].
use super::*;

mod edge;

use edge::{valid_probe_url, validate_certs_ingress_oidc, validate_observability};
use ipnet::Ipv4Net;
use jsonschema::error::ValidationErrorKind;
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::net::Ipv4Addr;
use std::path::{Path, PathBuf};

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
pub(crate) struct ValidationIssue {
    pub(crate) path: String,
    pub(crate) message: String,
    pub(crate) kind: &'static str,
}

const ALLOWED_VM_ROLES: &[&str] = &["router", "docker"];

pub(crate) fn validate_path(path: &Path) -> Result<Environment, Vec<ValidationIssue>> {
    let source = fs::read_to_string(path).map_err(|error| {
        vec![ValidationIssue::new(
            "$",
            format!("cannot read {}: {error}", path.display()),
            "io",
        )]
    })?;
    let base = path.parent().map(Path::to_path_buf);
    validate_source_with_base(&source, base.as_deref())
}

#[cfg(test)]
pub(crate) fn validate_source(source: &str) -> Result<Environment, Vec<ValidationIssue>> {
    validate_source_with_base(source, None)
}

pub(crate) fn validate_source_with_base(
    source: &str,
    config_dir: Option<&Path>,
) -> Result<Environment, Vec<ValidationIssue>> {
    let document: Value = serde_yaml::from_str(source).map_err(|error| {
        let location = error
            .location()
            .map(|location| format!(" at line {}, column {}", location.line(), location.column()))
            .unwrap_or_default();
        vec![ValidationIssue::new(
            "$",
            format!("invalid YAML{location}: {error}"),
            "syntax",
        )]
    })?;

    let schema = json_schema();
    let compiled = jsonschema::validator_for(&schema).map_err(|error| {
        vec![ValidationIssue::new(
            "$",
            format!("internal hypernetwork schema error: {error}"),
            "schema",
        )]
    })?;
    let mut issues = compiled
        .iter_errors(&document)
        .map(|error| {
            let mut path = pointer_to_json_path(&error.instance_path().to_string());
            if let ValidationErrorKind::Required { property } = error.kind() {
                if let Some(property) = property.as_str() {
                    path.push('.');
                    path.push_str(property);
                }
            }
            ValidationIssue::new(path, error.to_string(), "schema")
        })
        .collect::<Vec<_>>();
    if !issues.is_empty() {
        sort_and_deduplicate(&mut issues);
        return Err(issues);
    }

    let environment: Environment = serde_json::from_value(document).map_err(|error| {
        vec![ValidationIssue::new(
            "$",
            format!("cannot deserialize validated config: {error}"),
            "schema",
        )]
    })?;
    let issues = validate_references(&environment, config_dir);
    if issues.is_empty() {
        Ok(environment)
    } else {
        Err(issues)
    }
}

fn validate_references(
    environment: &Environment,
    config_dir: Option<&Path>,
) -> Vec<ValidationIssue> {
    let mut issues = Vec::new();
    let mut networks = BTreeMap::new();

    let probe = &environment.spec.resilience.network.egress_probe;
    if probe.enabled && !valid_probe_url(&probe.url) {
        issues.push(ValidationIssue::new(
            "$.spec.resilience.network.egressProbe.url",
            "egress probe URL must be http(s), include a host, and contain no credentials",
            "semantic",
        ));
    }

    validate_name_keys("$.spec.images", environment.spec.images.keys(), &mut issues);
    for (name, image) in &environment.spec.images {
        if let Some(issue) = image_tag_issue(name, image) {
            issues.push(issue);
        }
    }
    validate_name_keys(
        "$.spec.networks",
        environment.spec.networks.keys(),
        &mut issues,
    );
    validate_name_keys("$.spec.vms", environment.spec.vms.keys(), &mut issues);
    validate_dns_keys(
        "$.spec.networks",
        environment.spec.networks.keys(),
        &mut issues,
    );
    validate_dns_keys("$.spec.vms", environment.spec.vms.keys(), &mut issues);
    validate_volume_keys(&environment.spec.volumes, config_dir, &mut issues);

    for (name, network) in &environment.spec.networks {
        let base = json_path_key("$.spec.networks", name);
        let path = format!("{base}.cidr");
        match network.cidr.parse::<Ipv4Net>() {
            Ok(cidr) => {
                let canonical = cidr.trunc();
                if cidr != canonical {
                    issues.push(ValidationIssue::new(
                        path,
                        format!("CIDR must use its network address; expected {}", canonical),
                        "semantic",
                    ));
                }
                networks.insert(name.as_str(), canonical);
            }
            Err(error) => issues.push(ValidationIssue::new(
                path,
                format!("invalid IPv4 CIDR: {error}"),
                "semantic",
            )),
        }
        if network.backend == NetworkBackend::Docker {
            if network.dhcp {
                issues.push(ValidationIssue::new(
                    format!("{base}.dhcp"),
                    "backend docker networks must not enable DHCP".to_string(),
                    "semantic",
                ));
            }
            if network.nat_egress {
                issues.push(ValidationIssue::new(
                    format!("{base}.natEgress"),
                    "backend docker networks must set natEgress: false".to_string(),
                    "semantic",
                ));
            }
        }
    }

    let mut route_names = BTreeSet::new();
    for (index, route) in environment.spec.routes.iter().enumerate() {
        let base = format!("$.spec.routes[{index}]");
        if !route_names.insert(route.name.as_str()) {
            issues.push(ValidationIssue::new(
                format!("{base}.name"),
                format!("duplicate route name {:?}", route.name),
                "semantic",
            ));
        }
        require_network(&route.from, &format!("{base}.from"), &networks, &mut issues);
        require_network(&route.to, &format!("{base}.to"), &networks, &mut issues);
        match environment.spec.vms.get(&route.via) {
            None => issues.push(ValidationIssue::new(
                format!("{base}.via"),
                format!("route via references unknown VM {:?}", route.via),
                "semantic",
            )),
            Some(vm) => {
                if !vm.roles.iter().any(|role| role == "router") {
                    issues.push(ValidationIssue::new(
                        format!("{base}.via"),
                        format!("route via VM {:?} does not have role router", route.via),
                        "semantic",
                    ));
                }
                let attached = vm
                    .networks
                    .iter()
                    .map(|network| network.name.as_str())
                    .collect::<BTreeSet<_>>();
                for network in [&route.from, &route.to] {
                    if networks.contains_key(network.as_str())
                        && !attached.contains(network.as_str())
                    {
                        issues.push(ValidationIssue::new(
                            format!("{base}.via"),
                            format!(
                                "route via VM {:?} is not attached to network {:?}",
                                route.via, network
                            ),
                            "semantic",
                        ));
                    }
                }
            }
        }
    }

    let mut policy_names = BTreeSet::new();
    for (index, policy) in environment.spec.policies.iter().enumerate() {
        let base = format!("$.spec.policies[{index}]");
        if !policy_names.insert(policy.name.as_str()) {
            issues.push(ValidationIssue::new(
                format!("{base}.name"),
                format!("duplicate policy name {:?}", policy.name),
                "semantic",
            ));
        }
        require_network(
            &policy.network,
            &format!("{base}.network"),
            &networks,
            &mut issues,
        );
        if let Some(via) = policy.via.as_ref() {
            match environment.spec.vms.get(via) {
                None => issues.push(ValidationIssue::new(
                    format!("{base}.via"),
                    format!("policy via references unknown VM {via:?}"),
                    "semantic",
                )),
                Some(vm) => {
                    if !vm.roles.iter().any(|role| role == "router") {
                        issues.push(ValidationIssue::new(
                            format!("{base}.via"),
                            format!("policy via VM {via:?} does not have role router"),
                            "semantic",
                        ));
                    }
                    let attached = vm
                        .networks
                        .iter()
                        .map(|network| network.name.as_str())
                        .collect::<BTreeSet<_>>();
                    if networks.contains_key(policy.network.as_str())
                        && !attached.contains(policy.network.as_str())
                    {
                        issues.push(ValidationIssue::new(
                            format!("{base}.via"),
                            format!(
                                "policy via VM {via:?} is not attached to network {:?}",
                                policy.network
                            ),
                            "semantic",
                        ));
                    }
                    for allow in &policy.allow {
                        if allow.to == "internet" {
                            continue;
                        }
                        if networks.contains_key(allow.to.as_str())
                            && !attached.contains(allow.to.as_str())
                        {
                            issues.push(ValidationIssue::new(
                                format!("{base}.via"),
                                format!(
                                    "policy via VM {via:?} is not attached to network {:?}",
                                    allow.to
                                ),
                                "semantic",
                            ));
                        }
                    }
                }
            }
        }
        for (allow_index, allow) in policy.allow.iter().enumerate() {
            let allow_base = format!("{base}.allow[{allow_index}]");
            if allow.to == "internet" {
                let source = &policy.network;
                let source_is_docker = environment
                    .spec
                    .networks
                    .get(source)
                    .is_some_and(|network| network.backend == NetworkBackend::Docker);
                let has_router = environment.spec.vms.values().any(|vm| {
                    vm.roles.iter().any(|r| r == "router")
                        && vm.networks.iter().any(|n| n.name == *source)
                        && vm.networks.iter().any(|n| {
                            environment
                                .spec
                                .networks
                                .get(&n.name)
                                .is_some_and(|net| net.nat_egress)
                        })
                });
                // Docker-backend sources may forward to internet without local
                // MASQUERADE; peer routers on parent nets provide NAT.
                if !has_router && !source_is_docker {
                    issues.push(ValidationIssue::new(
                        format!("{allow_base}.to"),
                        format!(
                            "policy {:?} allow to internet requires a router on {:?} that also attaches a natEgress network",
                            policy.name, source
                        ),
                        "semantic",
                    ));
                }
            } else {
                require_network(
                    &allow.to,
                    &format!("{allow_base}.to"),
                    &networks,
                    &mut issues,
                );
            }
            match allow.proto {
                Protocol::Icmp if !allow.ports.is_empty() => {
                    issues.push(ValidationIssue::new(
                        format!("{allow_base}.ports"),
                        "ICMP rules must not declare ports",
                        "semantic",
                    ));
                }
                Protocol::Tcp | Protocol::Udp if allow.ports.is_empty() => {
                    issues.push(ValidationIssue::new(
                        format!("{allow_base}.ports"),
                        "TCP/UDP rules require at least one port",
                        "semantic",
                    ));
                }
                _ => {}
            }
            for (port_index, port) in allow.ports.iter().enumerate() {
                if *port == 0 {
                    issues.push(ValidationIssue::new(
                        format!("{allow_base}.ports[{port_index}]"),
                        "port must be in 1...65535",
                        "semantic",
                    ));
                }
            }
        }
    }

    let mut assigned_ips: BTreeMap<(&str, Ipv4Addr), (&str, usize)> = BTreeMap::new();
    let mut host_binds: BTreeMap<(String, u16), String> = BTreeMap::new();
    validate_port_list(
        &environment.spec.ports,
        "$.spec.ports",
        None,
        &environment.spec.vms,
        &mut host_binds,
        &mut issues,
    );

    for (vm_name, vm) in &environment.spec.vms {
        let vm_base = json_path_key("$.spec.vms", vm_name);
        if !environment.spec.images.contains_key(&vm.from) {
            issues.push(ValidationIssue::new(
                format!("{vm_base}.from"),
                format!("unknown image {:?}", vm.from),
                "semantic",
            ));
        }
        for (role_index, role) in vm.roles.iter().enumerate() {
            if !ALLOWED_VM_ROLES.contains(&role.as_str()) {
                issues.push(ValidationIssue::new(
                    format!("{vm_base}.roles[{role_index}]"),
                    format!("unsupported VM role {role:?}; allowed: router, docker"),
                    "semantic",
                ));
            }
        }
        validate_port_list(
            &vm.ports,
            &format!("{vm_base}.ports"),
            Some(vm_name.as_str()),
            &environment.spec.vms,
            &mut host_binds,
            &mut issues,
        );
        validate_vm_mounts(
            vm_name,
            &vm.mounts,
            &environment.spec.volumes,
            &vm_base,
            &mut issues,
        );
        validate_vm_containers(vm_name, vm, &vm_base, config_dir, &mut issues);
        if let Some(logs) = &vm.logs {
            validate_vm_logs(&vm_base, logs, &mut issues);
        }
        if (!vm.compose_files.is_empty() || !vm.containers.is_empty())
            && !vm.networks.iter().any(|attachment| {
                environment
                    .spec
                    .networks
                    .get(&attachment.name)
                    .is_some_and(|network| network.backend == NetworkBackend::Docker)
            })
        {
            issues.push(ValidationIssue::new(
                format!("{vm_base}.networks"),
                "container DNS requires an attached backend: docker network",
                "semantic",
            ));
        }
        if let Some(0) = vm.cpus {
            issues.push(ValidationIssue::new(
                format!("{vm_base}.cpus"),
                "cpus must be greater than zero".to_string(),
                "semantic",
            ));
        }
        if let Some(memory) = &vm.memory {
            if let Err(message) = crate::vm_create::parse_memory_mib(memory) {
                issues.push(ValidationIssue::new(
                    format!("{vm_base}.memory"),
                    message,
                    "semantic",
                ));
            }
        }
        let mut attachments = BTreeSet::new();
        let mut has_vmnet_attachment = false;
        for (index, attachment) in vm.networks.iter().enumerate() {
            let base = format!("{vm_base}.networks[{index}]");
            if !attachments.insert(attachment.name.as_str()) {
                issues.push(ValidationIssue::new(
                    format!("{base}.name"),
                    format!("VM has duplicate attachment to {:?}", attachment.name),
                    "semantic",
                ));
            }
            let Some(cidr) = networks.get(attachment.name.as_str()) else {
                issues.push(ValidationIssue::new(
                    format!("{base}.name"),
                    format!("unknown network {:?}", attachment.name),
                    "semantic",
                ));
                continue;
            };
            let is_docker_backend = environment
                .spec
                .networks
                .get(&attachment.name)
                .is_some_and(|network| network.backend == NetworkBackend::Docker);
            if !is_docker_backend {
                has_vmnet_attachment = true;
            }
            match attachment.ip.parse::<Ipv4Addr>() {
                Err(error) => issues.push(ValidationIssue::new(
                    format!("{base}.ip"),
                    format!("invalid IPv4 address: {error}"),
                    "semantic",
                )),
                Ok(ip) if !cidr.contains(&ip) => issues.push(ValidationIssue::new(
                    format!("{base}.ip"),
                    format!("IP {ip} is not in CIDR {cidr}"),
                    "semantic",
                )),
                Ok(ip) if ip == cidr.network() || ip == cidr.broadcast() => {
                    issues.push(ValidationIssue::new(
                        format!("{base}.ip"),
                        format!("IP {ip} is a reserved network/broadcast address in {cidr}"),
                        "semantic",
                    ));
                }
                Ok(ip) if host_offset(*cidr, ip) <= 1 => issues.push(ValidationIssue::new(
                    format!("{base}.ip"),
                    format!("IP {ip} is reserved for gateway/DNS (.0) or future use (.1)"),
                    "semantic",
                )),
                Ok(ip) => {
                    if is_docker_backend && host_offset(*cidr, ip) != 2 {
                        issues.push(ValidationIssue::new(
                            format!("{base}.ip"),
                            format!(
                                "backend docker network {:?} requires router IP .2, got {ip}",
                                attachment.name
                            ),
                            "semantic",
                        ));
                    }
                    if let Some((other_vm, other_index)) =
                        assigned_ips.insert((attachment.name.as_str(), ip), (vm_name, index))
                    {
                        issues.push(ValidationIssue::new(
                            format!("{base}.ip"),
                            format!(
                                "IP {ip} collides with {}.networks[{other_index}].ip",
                                json_path_key("$.spec.vms", other_vm)
                            ),
                            "semantic",
                        ));
                    }
                    if environment
                        .spec
                        .networks
                        .get(&attachment.name)
                        .is_some_and(|network| network.dhcp)
                    {
                        issues.push(ValidationIssue::new(
                            format!("{base}.ip"),
                            format!(
                                "static IP {ip} collides with DHCP enabled on network {:?}",
                                attachment.name
                            ),
                            "semantic",
                        ));
                    }
                }
            }
        }
        let attaches_docker_backend = vm.networks.iter().any(|attachment| {
            environment
                .spec
                .networks
                .get(&attachment.name)
                .is_some_and(|network| network.backend == NetworkBackend::Docker)
        });
        if attaches_docker_backend {
            if !has_vmnet_attachment {
                issues.push(ValidationIssue::new(
                    format!("{vm_base}.networks"),
                    "VM attached to a backend docker network also needs a vmnet attachment"
                        .to_string(),
                    "semantic",
                ));
            }
            let has_docker = vm.roles.iter().any(|role| role == "docker");
            let has_router = vm.roles.iter().any(|role| role == "router");
            if !has_docker || !has_router {
                issues.push(ValidationIssue::new(
                    format!("{vm_base}.roles"),
                    "VM attached to a backend docker network requires roles [docker, router]"
                        .to_string(),
                    "semantic",
                ));
            }
        }
        let mut dependencies = BTreeSet::new();
        for (index, dependency) in vm.depends_on.iter().enumerate() {
            let path = format!("{vm_base}.dependsOn[{index}]");
            if dependency == vm_name {
                issues.push(ValidationIssue::new(
                    path,
                    "VM cannot depend on itself",
                    "semantic",
                ));
            } else if !environment.spec.vms.contains_key(dependency) {
                issues.push(ValidationIssue::new(
                    path,
                    format!("unknown VM dependency {dependency:?}"),
                    "semantic",
                ));
            } else if !dependencies.insert(dependency.as_str()) {
                issues.push(ValidationIssue::new(
                    path,
                    format!("duplicate VM dependency {dependency:?}"),
                    "semantic",
                ));
            }
        }
    }

    for (name, network) in &environment.spec.networks {
        if network.backend != NetworkBackend::Docker {
            continue;
        }
        let owners = environment
            .spec
            .vms
            .iter()
            .filter(|(_, vm)| {
                vm.networks
                    .iter()
                    .any(|attachment| attachment.name == *name)
            })
            .map(|(vm_name, _)| vm_name.as_str())
            .collect::<Vec<_>>();
        if owners.len() != 1 {
            issues.push(ValidationIssue::new(
                format!("{}.backend", json_path_key("$.spec.networks", name)),
                format!(
                    "backend docker network {:?} requires exactly one attached VM, found {}",
                    name,
                    owners.len()
                ),
                "semantic",
            ));
        }
    }

    detect_dependency_cycles(&environment.spec.vms, &mut issues);
    validate_certs_ingress_oidc(environment, &mut issues);
    validate_observability(environment, &mut issues);
    crate::kubernetes::validate(environment, config_dir, &mut issues);
    issues.extend(crate::controllers::validate_config(environment));
    sort_and_deduplicate(&mut issues);
    issues
}

/// Collect all declared port forwards from an environment (stack + VM level).
pub(crate) fn collect_port_forwards(
    environment: &Environment,
) -> Result<Vec<PortForward>, Vec<ValidationIssue>> {
    let mut issues = Vec::new();
    let mut host_binds = BTreeMap::new();
    let mut forwards = Vec::new();
    collect_port_list(
        &environment.spec.ports,
        "$.spec.ports",
        None,
        &environment.spec.vms,
        &mut host_binds,
        &mut forwards,
        &mut issues,
    );
    for (vm_name, vm) in &environment.spec.vms {
        collect_port_list(
            &vm.ports,
            &format!("{}.ports", json_path_key("$.spec.vms", vm_name)),
            Some(vm_name.as_str()),
            &environment.spec.vms,
            &mut host_binds,
            &mut forwards,
            &mut issues,
        );
    }
    if issues.is_empty() {
        Ok(forwards)
    } else {
        Err(issues)
    }
}

fn validate_port_list(
    entries: &[String],
    base: &str,
    default_vm: Option<&str>,
    vms: &BTreeMap<String, VmConfig>,
    host_binds: &mut BTreeMap<(String, u16), String>,
    issues: &mut Vec<ValidationIssue>,
) {
    let mut forwards = Vec::new();
    collect_port_list(
        entries,
        base,
        default_vm,
        vms,
        host_binds,
        &mut forwards,
        issues,
    );
}

fn collect_port_list(
    entries: &[String],
    base: &str,
    default_vm: Option<&str>,
    vms: &BTreeMap<String, VmConfig>,
    host_binds: &mut BTreeMap<(String, u16), String>,
    forwards: &mut Vec<PortForward>,
    issues: &mut Vec<ValidationIssue>,
) {
    for (index, entry) in entries.iter().enumerate() {
        let path = format!("{base}[{index}]");
        match parse_port_forward(entry, default_vm) {
            Ok(forward) => {
                if forward.bind == "0.0.0.0" {
                    issues.push(ValidationIssue::new(
                        path.clone(),
                        "Alpha rejects bind 0.0.0.0; use 127.0.0.1 (Ingress is loopback-only until v0.2)",
                        "semantic",
                    ));
                } else if forward.bind != "127.0.0.1" {
                    issues.push(ValidationIssue::new(
                        path.clone(),
                        format!(
                            "unsupported bind address {:?}; Alpha only allows 127.0.0.1",
                            forward.bind
                        ),
                        "semantic",
                    ));
                }
                if !vms.contains_key(&forward.vm) {
                    issues.push(ValidationIssue::new(
                        path.clone(),
                        format!("port forward references unknown VM {:?}", forward.vm),
                        "semantic",
                    ));
                }
                let key = (forward.bind.clone(), forward.host_port);
                if let Some(other) = host_binds.insert(key.clone(), path.clone()) {
                    issues.push(ValidationIssue::new(
                        path.clone(),
                        format!(
                            "host bind {}:{} collides with {other}",
                            forward.bind, forward.host_port
                        ),
                        "semantic",
                    ));
                }
                forwards.push(forward);
            }
            Err(message) => issues.push(ValidationIssue::new(path, message, "semantic")),
        }
    }
}

/// Parse `"8080:80"`, `"127.0.0.1:8080:80"`, `"8080:web:80"`, or `"127.0.0.1:8080:web:80"`.
pub(crate) fn parse_port_forward(
    raw: &str,
    default_vm: Option<&str>,
) -> Result<PortForward, String> {
    let parts = raw.split(':').collect::<Vec<_>>();
    let (bind, host_port, vm, guest_port) = match parts.as_slice() {
        [host, guest] => {
            let vm = default_vm.ok_or_else(|| {
                "stack-level port requires VM name (hostPort:vm:guestPort)".to_string()
            })?;
            (
                "127.0.0.1".to_string(),
                parse_port_number(host, "host port")?,
                vm.to_string(),
                parse_port_number(guest, "guest port")?,
            )
        }
        [left, middle, right] => {
            if middle.chars().all(|c| c.is_ascii_digit()) {
                // bind:hostPort:guestPort (VM-level)
                let vm = default_vm.ok_or_else(|| {
                    "stack-level port with bind requires VM name (bind:hostPort:vm:guestPort)"
                        .to_string()
                })?;
                (
                    (*left).to_string(),
                    parse_port_number(middle, "host port")?,
                    vm.to_string(),
                    parse_port_number(right, "guest port")?,
                )
            } else {
                // hostPort:vm:guestPort
                (
                    "127.0.0.1".to_string(),
                    parse_port_number(left, "host port")?,
                    (*middle).to_string(),
                    parse_port_number(right, "guest port")?,
                )
            }
        }
        [bind, host, vm, guest] => (
            (*bind).to_string(),
            parse_port_number(host, "host port")?,
            (*vm).to_string(),
            parse_port_number(guest, "guest port")?,
        ),
        _ => {
            return Err(
                "invalid port forward; expected hostPort:guestPort, bind:hostPort:guestPort, hostPort:vm:guestPort, or bind:hostPort:vm:guestPort"
                    .to_string(),
            )
        }
    };
    if vm.is_empty() {
        return Err("port forward VM name must not be empty".to_string());
    }
    Ok(PortForward {
        bind,
        host_port,
        vm,
        guest_port,
        source: raw.to_string(),
    })
}

fn parse_port_number(value: &str, label: &str) -> Result<u16, String> {
    let port = value
        .parse::<u16>()
        .map_err(|_| format!("invalid {label}: {value}"))?;
    if port == 0 {
        return Err(format!("{label} must be in 1...65535"));
    }
    Ok(port)
}

fn detect_dependency_cycles(vms: &BTreeMap<String, VmConfig>, issues: &mut Vec<ValidationIssue>) {
    fn visit<'a>(
        vm: &'a str,
        vms: &'a BTreeMap<String, VmConfig>,
        visiting: &mut Vec<&'a str>,
        visited: &mut BTreeSet<&'a str>,
        issues: &mut Vec<ValidationIssue>,
    ) {
        if visited.contains(vm) {
            return;
        }
        if let Some(position) = visiting.iter().position(|candidate| *candidate == vm) {
            let mut cycle = visiting[position..].to_vec();
            cycle.push(vm);
            issues.push(ValidationIssue::new(
                format!("{}.dependsOn", json_path_key("$.spec.vms", vm)),
                format!("dependency cycle: {}", cycle.join(" -> ")),
                "semantic",
            ));
            return;
        }
        visiting.push(vm);
        if let Some(config) = vms.get(vm) {
            for dependency in &config.depends_on {
                if vms.contains_key(dependency) {
                    visit(dependency, vms, visiting, visited, issues);
                }
            }
        }
        visiting.pop();
        visited.insert(vm);
    }

    let mut visited = BTreeSet::new();
    for vm in vms.keys() {
        visit(vm, vms, &mut Vec::new(), &mut visited, issues);
    }
}

fn validate_name_keys<'a>(
    base: &str,
    names: impl Iterator<Item = &'a String>,
    issues: &mut Vec<ValidationIssue>,
) {
    for name in names {
        if !valid_name(name) {
            issues.push(ValidationIssue::new(
                json_path_key(base, name),
                "name must be 1-63 ASCII characters: alphanumeric, dot, dash, or underscore",
                "semantic",
            ));
        }
    }
}

fn validate_vm_logs(vm_base: &str, logs: &VmLogsConfig, issues: &mut Vec<ValidationIssue>) {
    let mut seen = BTreeSet::new();
    for (index, unit) in logs.journald.iter().enumerate() {
        let path = format!("{vm_base}.logs.journald[{index}]");
        if !valid_systemd_unit(unit) {
            issues.push(ValidationIssue::new(
                path.clone(),
                "journald unit must be 1-256 chars: alphanumeric start, then letters, digits, @._-\\, with a type suffix (e.g. .service)",
                "semantic",
            ));
        }
        if !seen.insert(unit.as_str()) {
            issues.push(ValidationIssue::new(
                path,
                format!("duplicate journald unit {:?}", unit),
                "semantic",
            ));
        }
    }
}

/// Whether `unit` is a syntactically valid systemd unit name for journald config.
pub(crate) fn is_valid_systemd_unit(unit: &str) -> bool {
    valid_systemd_unit(unit)
}

fn valid_systemd_unit(unit: &str) -> bool {
    if unit.is_empty() || unit.len() > 256 || !unit.contains('.') {
        return false;
    }
    let mut chars = unit.bytes();
    let first = chars.next().unwrap_or(0);
    if !first.is_ascii_alphanumeric() {
        return false;
    }
    chars.all(|byte| {
        byte.is_ascii_alphanumeric() || matches!(byte, b'@' | b'.' | b'-' | b'_' | b'\\')
    })
}

/// Journald units declared for a VM config key in hypernetwork.config.yaml.
pub(crate) fn journald_units_for_vm_config(vm: &VmConfig) -> &[String] {
    vm.logs
        .as_ref()
        .map(|logs| logs.journald.as_slice())
        .unwrap_or(&[])
}

/// Resolve journald units for a runtime VM id (`{project}/{vm}`) from a stack environment.
pub(crate) fn journald_units_for_runtime_vm(environment: &Environment, vm_id: &str) -> Vec<String> {
    let Some((project, vm_key)) = split_runtime_vm_id(vm_id) else {
        return Vec::new();
    };
    if environment.spec.project != project {
        return Vec::new();
    }
    environment
        .spec
        .vms
        .get(&vm_key)
        .map(|vm| journald_units_for_vm_config(vm).to_vec())
        .unwrap_or_default()
}

/// Split `{project}/{vm}` runtime id into config project segment and VM key.
pub(crate) fn split_runtime_vm_id(vm_id: &str) -> Option<(String, String)> {
    let slash = vm_id.find('/')?;
    let project = vm_id[..slash].to_string();
    let vm_key = vm_id[slash + 1..].to_string();
    if project.is_empty() || vm_key.is_empty() || !valid_name(&project) || !valid_name(&vm_key) {
        return None;
    }
    Some((project, vm_key))
}

fn valid_name(name: &str) -> bool {
    (1..=63).contains(&name.len())
        && name.bytes().enumerate().all(|(index, byte)| {
            byte.is_ascii_alphanumeric() || (index > 0 && matches!(byte, b'.' | b'-' | b'_'))
        })
}

fn validate_dns_keys<'a>(
    base: &str,
    names: impl Iterator<Item = &'a String>,
    issues: &mut Vec<ValidationIssue>,
) {
    for name in names {
        if !valid_dns_label(name) {
            issues.push(ValidationIssue::new(
                json_path_key(base, name),
                "DNS-visible name must be lowercase a-z, 0-9, hyphen; never svc",
                "semantic",
            ));
        }
    }
}

/// Ingress route hosts become Caddyfile site addresses, certificate SANs and
/// `ca/issued/<host>` directory names, so they must be strict DNS names under
/// `.svc.{spec.domain}` inside the CA's permitted zone (F59).
pub(crate) fn validate_ingress_host(host: &str, domain: &str) -> Result<(), String> {
    let suffix = format!(".svc.{domain}");
    if !crate::certs::valid_cert_hostname(host) {
        return Err(format!(
            "ingress route host {host:?} must be a lowercase DNS name (labels a-z, 0-9, '-', max 63 chars)"
        ));
    }
    if !host.ends_with(&suffix) || host.len() == suffix.len() {
        return Err(format!(
            "ingress route host {host:?} must be <name>{suffix}"
        ));
    }
    if !crate::certs::permitted_san(host) {
        return Err(format!(
            "ingress route host {host:?} must be under vz.test (spec.domain {domain:?}); the local CA only signs vz.test and localhost"
        ));
    }
    Ok(())
}

fn valid_dns_label(name: &str) -> bool {
    name != "svc"
        && (1..=63).contains(&name.len())
        && name.bytes().enumerate().all(|(index, byte)| {
            byte.is_ascii_lowercase() || byte.is_ascii_digit() || (index > 0 && byte == b'-')
        })
        && name
            .as_bytes()
            .last()
            .is_some_and(u8::is_ascii_alphanumeric)
}

/// A set tag must be valid; without a tag the upstream alias must be clone-safe.
fn image_tag_issue(name: &str, image: &ImageConfig) -> Option<ValidationIssue> {
    let path = format!("{}.tag", json_path_key("$.spec.images", name));
    match &image.tag {
        Some(tag) if !valid_image_tag(tag) => Some(ValidationIssue::new(
            path,
            "image tag must be 1-64 ASCII characters: alphanumeric, dot, dash, or underscore",
            "semantic",
        )),
        None if !crate::image::is_clone_safe(&image.from) => Some(ValidationIssue::new(
            path,
            format!(
                "image {} is not clone-safe; set tag to bake and seal it",
                image.from
            ),
            "semantic",
        )),
        _ => None,
    }
}

pub(crate) fn valid_image_tag(tag: &str) -> bool {
    (1..=64).contains(&tag.len())
        && tag.bytes().enumerate().all(|(index, byte)| {
            byte.is_ascii_alphanumeric() || (index > 0 && matches!(byte, b'.' | b'-' | b'_'))
        })
}

pub(crate) fn valid_volume_name(name: &str) -> bool {
    if name == VIRTIOFS_DEVICE_TAG {
        return false;
    }
    (1..=36).contains(&name.len())
        && name.bytes().enumerate().all(|(index, byte)| {
            byte.is_ascii_alphanumeric() || (index > 0 && matches!(byte, b'-' | b'_'))
        })
}

fn validate_volume_keys(
    volumes: &BTreeMap<String, String>,
    config_dir: Option<&Path>,
    issues: &mut Vec<ValidationIssue>,
) {
    let policy = crate::host_paths::HostPathPolicy::from_env();
    for (name, path) in volumes {
        let base = json_path_key("$.spec.volumes", name);
        if !valid_volume_name(name) {
            issues.push(ValidationIssue::new(
                base.clone(),
                format!(
                    "volume name must be 1-36 chars [A-Za-z0-9][A-Za-z0-9_-]* and must not be reserved tag {VIRTIOFS_DEVICE_TAG:?}"
                ),
                "semantic",
            ));
        }
        if path.trim().is_empty() {
            issues.push(ValidationIssue::new(
                base.clone(),
                "volume path must not be empty",
                "semantic",
            ));
            continue;
        }
        if config_dir.is_none() && !Path::new(path).is_absolute() {
            // Relative path without config dir (string-only validate): skip
            // existence and trust-boundary checks.
            continue;
        }
        if let Err(message) = policy.check_volume(path, config_dir) {
            issues.push(ValidationIssue::new(base, message, "semantic"));
        }
    }
}

/// Resolve a `spec.volumes` entry for apply: runs the same trust-boundary
/// check as validate (symlinks resolved, sensitive paths denied, outside the
/// stack directory only via host allowlist) and returns the canonical path.
pub(crate) fn checked_volume_path(path: &str, config_dir: &Path) -> Result<PathBuf, String> {
    crate::host_paths::HostPathPolicy::from_env().check_volume(path, Some(config_dir))
}

pub(crate) fn resolve_volume_path(path: &str, config_dir: Option<&Path>) -> Option<PathBuf> {
    let raw = PathBuf::from(path);
    if raw.is_absolute() {
        return Some(raw);
    }
    config_dir.map(|dir| dir.join(raw))
}

fn validate_vm_containers(
    vm_name: &str,
    vm: &VmConfig,
    vm_base: &str,
    config_dir: Option<&Path>,
    issues: &mut Vec<ValidationIssue>,
) {
    let has_docker = vm.roles.iter().any(|role| role == "docker");
    if !has_docker {
        if !vm.compose_files.is_empty() {
            issues.push(ValidationIssue::new(
                format!("{vm_base}.composeFiles"),
                format!("composeFiles requires roles to include docker (VM {vm_name})"),
                "semantic",
            ));
        }
        if !vm.containers.is_empty() {
            issues.push(ValidationIssue::new(
                format!("{vm_base}.containers"),
                format!("containers requires roles to include docker (VM {vm_name})"),
                "semantic",
            ));
        }
        return;
    }

    for (index, compose_file) in vm.compose_files.iter().enumerate() {
        let path = format!("{vm_base}.composeFiles[{index}]");
        if compose_file.trim().is_empty() {
            issues.push(ValidationIssue::new(
                path,
                "compose file path must not be empty",
                "semantic",
            ));
            continue;
        }
        let Some(resolved) = resolve_volume_path(compose_file, config_dir) else {
            // Without config_dir (inline tests) skip existence checks.
            continue;
        };
        if !resolved.is_file() {
            issues.push(ValidationIssue::new(
                path,
                format!("compose file not found: {}", resolved.display()),
                "semantic",
            ));
        }
    }

    for (name, container) in &vm.containers {
        let base = json_path_key(&format!("{vm_base}.containers"), name);
        if !valid_container_name(name) {
            issues.push(ValidationIssue::new(
                base.clone(),
                "container name must be 1-63 ASCII characters: alphanumeric, underscore, dot, or dash",
                "semantic",
            ));
        }
        if !valid_dns_label(name) {
            issues.push(ValidationIssue::new(
                base.clone(),
                "container DNS name must be lowercase a-z, 0-9, hyphen; never svc",
                "semantic",
            ));
        }
        if container.image.trim().is_empty() {
            issues.push(ValidationIssue::new(
                format!("{base}.image"),
                "container image must not be empty",
                "semantic",
            ));
        }
        for (index, publish) in container.ports.iter().enumerate() {
            if let Err(message) = validate_container_publish(publish) {
                issues.push(ValidationIssue::new(
                    format!("{base}.ports[{index}]"),
                    message,
                    "semantic",
                ));
            }
        }
        for (index, volume) in container.volumes.iter().enumerate() {
            if let Err(message) = validate_container_volume(volume, config_dir) {
                issues.push(ValidationIssue::new(
                    format!("{base}.volumes[{index}]"),
                    message,
                    "semantic",
                ));
            }
        }
        if let Some(restart) = &container.restart {
            if !valid_restart_policy(restart) {
                issues.push(ValidationIssue::new(
                    format!("{base}.restart"),
                    format!(
                        "unsupported restart policy {restart:?}; allowed: no, always, on-failure, unless-stopped"
                    ),
                    "semantic",
                ));
            }
        }
    }
}

fn valid_container_name(name: &str) -> bool {
    (1..=63).contains(&name.len())
        && name.bytes().enumerate().all(|(index, byte)| {
            byte.is_ascii_alphanumeric() || (index > 0 && matches!(byte, b'_' | b'.' | b'-'))
        })
}

fn valid_restart_policy(policy: &str) -> bool {
    matches!(policy, "no" | "always" | "on-failure" | "unless-stopped")
        || policy.starts_with("on-failure:")
}

/// Validate a Docker `-p` publish string (`80`, `8080:80`, `127.0.0.1:8080:80`, optional `/tcp`).
fn validate_container_publish(raw: &str) -> Result<(), String> {
    let without_proto = raw.split('/').next().unwrap_or(raw);
    if without_proto.is_empty() {
        return Err("publish spec must not be empty".into());
    }
    let parts = without_proto.split(':').collect::<Vec<_>>();
    if !(1..=3).contains(&parts.len()) {
        return Err(format!(
            "invalid publish {raw:?}; expected PORT, HOST:CONTAINER, or IP:HOST:CONTAINER"
        ));
    }
    let container_port = parts.last().copied().unwrap_or("");
    if container_port.parse::<u16>().is_err() {
        return Err(format!("invalid container port in publish {raw:?}"));
    }
    if parts.len() >= 2 {
        let host_port = parts[parts.len() - 2];
        if host_port.parse::<u16>().is_err() {
            return Err(format!("invalid host port in publish {raw:?}"));
        }
    }
    if parts.len() == 3 {
        let bind = parts[0];
        if bind.parse::<Ipv4Addr>().is_err() && bind != "localhost" {
            return Err(format!(
                "invalid bind address in publish {raw:?}; use IPv4 or localhost"
            ));
        }
    }
    Ok(())
}

fn validate_container_volume(raw: &str, config_dir: Option<&Path>) -> Result<(), String> {
    let parts = raw.split(':').collect::<Vec<_>>();
    if parts.len() < 2 || parts.len() > 3 {
        return Err(format!(
            "invalid volume {raw:?}; expected HOST:CONTAINER or HOST:CONTAINER:ro|rw"
        ));
    }
    if parts[0].is_empty() || parts[1].is_empty() {
        return Err(format!(
            "invalid volume {raw:?}; host and container paths required"
        ));
    }
    if !parts[1].starts_with('/') {
        return Err(format!(
            "container volume target must be absolute: {:?}",
            parts[1]
        ));
    }
    if parts.len() == 3 && !matches!(parts[2], "ro" | "rw") {
        return Err(format!(
            "invalid volume mode {:?}; expected ro or rw",
            parts[2]
        ));
    }
    let host = parts[0];
    if let Some(resolved) = resolve_volume_path(host, config_dir) {
        // Parent may not exist yet; only reject empty host path after resolve.
        if resolved.as_os_str().is_empty() {
            return Err(format!("cannot resolve volume host path {host:?}"));
        }
    }
    Ok(())
}

fn validate_vm_mounts(
    vm_name: &str,
    mounts: &[VmMount],
    volumes: &BTreeMap<String, String>,
    vm_base: &str,
    issues: &mut Vec<ValidationIssue>,
) {
    let mut targets = BTreeSet::new();
    let mut sources = BTreeSet::new();
    for (index, mount) in mounts.iter().enumerate() {
        let base = format!("{vm_base}.mounts[{index}]");
        if !volumes.contains_key(&mount.source) {
            issues.push(ValidationIssue::new(
                format!("{base}.source"),
                format!(
                    "mount source {:?} references unknown volume (VM {vm_name})",
                    mount.source
                ),
                "semantic",
            ));
        } else if !sources.insert(mount.source.as_str()) {
            issues.push(ValidationIssue::new(
                format!("{base}.source"),
                format!("duplicate mount source {:?}", mount.source),
                "semantic",
            ));
        }
        if !mount.target.starts_with('/') || mount.target.len() < 2 {
            issues.push(ValidationIssue::new(
                format!("{base}.target"),
                "mount target must be an absolute path (not /)",
                "semantic",
            ));
        } else if !targets.insert(mount.target.as_str()) {
            issues.push(ValidationIssue::new(
                format!("{base}.target"),
                format!("duplicate mount target {:?}", mount.target),
                "semantic",
            ));
        }
    }
}

fn require_network(
    name: &str,
    path: &str,
    networks: &BTreeMap<&str, Ipv4Net>,
    issues: &mut Vec<ValidationIssue>,
) {
    if !networks.contains_key(name) {
        issues.push(ValidationIssue::new(
            path,
            format!("unknown network {name:?}"),
            "semantic",
        ));
    }
}

fn host_offset(cidr: Ipv4Net, ip: Ipv4Addr) -> u32 {
    u32::from(ip) - u32::from(cidr.network())
}

fn sort_and_deduplicate(issues: &mut Vec<ValidationIssue>) {
    issues.sort_by(|left, right| {
        (&left.path, &left.message, left.kind).cmp(&(&right.path, &right.message, right.kind))
    });
    issues.dedup_by(|left, right| {
        left.path == right.path && left.message == right.message && left.kind == right.kind
    });
}

pub(super) fn pointer_to_json_path(pointer: &str) -> String {
    let mut path = "$".to_string();
    for segment in pointer.split('/').skip(1) {
        let segment = segment.replace("~1", "/").replace("~0", "~");
        if segment.chars().all(|character| character.is_ascii_digit()) {
            path.push('[');
            path.push_str(&segment);
            path.push(']');
        } else if segment
            .chars()
            .all(|character| character.is_ascii_alphanumeric() || matches!(character, '_' | '-'))
        {
            path.push('.');
            path.push_str(&segment);
        } else {
            path.push_str(&format!("[{}]", json!(segment)));
        }
    }
    path
}

pub(super) fn json_path_key(base: &str, key: &str) -> String {
    if key.chars().enumerate().all(|(index, character)| {
        character.is_ascii_alphanumeric() || (index > 0 && character == '_')
    }) {
        format!("{base}.{key}")
    } else {
        format!("{base}[{}]", json!(key))
    }
}

impl ValidationIssue {
    pub(crate) fn new(
        path: impl Into<String>,
        message: impl Into<String>,
        kind: &'static str,
    ) -> Self {
        Self {
            path: path.into(),
            message: message.into(),
            kind,
        }
    }
}
