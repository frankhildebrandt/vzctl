//! Local network and VM keys (including route/policy/dependsOn references)
//! stay stable. Translate addresses and DNS authorities, never arbitrary text.
use super::inventory::{self, Inventory};
use super::{invalid, Change, Checked};
use crate::config::{self, Environment, IngressUpstream, NetworkBackend};
use ipnet::Ipv4Net;
use std::collections::{BTreeMap, BTreeSet};
use std::net::Ipv4Addr;

pub(super) fn apply(
    env: &mut Environment,
    project: &str,
    inventory: &mut Inventory,
) -> Checked<Vec<Change>> {
    let domain = format!("{project}.vz.test");
    let mut changes = vec![];
    let mut refs = References::new(env, &domain)?;
    assign_networks(env, inventory, &mut refs, &mut changes)?;
    assign_ports(env, inventory, &mut refs, &mut changes)?;
    refs.rewrite(env)?;
    changes.insert(0, change("$.spec.domain", &env.spec.domain, &domain));
    changes.insert(0, change("$.spec.project", &env.spec.project, project));
    changes.insert(0, change("$.metadata.name", &env.metadata.name, project));
    env.metadata.name = project.to_owned();
    env.spec.project = project.to_owned();
    env.spec.domain = domain;
    Ok(changes)
}

fn change(path: impl Into<String>, from: impl ToString, to: impl ToString) -> Change {
    Change {
        path: path.into(),
        from: from.to_string(),
        to: to.to_string(),
    }
}

fn assign_networks(
    env: &mut Environment,
    used: &mut Inventory,
    refs: &mut References,
    changes: &mut Vec<Change>,
) -> Checked<()> {
    let mut ranges = Vec::new();
    for (path, raw) in inventory::cidrs(env) {
        let old = inventory::parse_cidr(&path, raw)?;
        if let Some((other, _, _)) = ranges
            .iter()
            .find(|(_, _, cidr)| inventory::overlaps(old, *cidr))
        {
            return Err(invalid(
                path,
                format!("source range overlaps {other}; resolve the overlap before forking"),
            ));
        }
        ranges.push((path, raw.to_owned(), old));
    }
    // Allocate large networks first to avoid fragmenting the available space.
    ranges.sort_by_key(|(_, _, old)| old.prefix_len());
    let mut replacements = BTreeMap::new();
    for (path, raw, old) in ranges {
        let new = used.allocate_network(old, &path)?;
        changes.push(change(path, old, new));
        refs.networks.push(old);
        replacements.insert(raw, (old, new));
    }
    let mut by_name = BTreeMap::new();
    for (key, network) in &mut env.spec.networks {
        let (old, new) = replacements[&network.cidr];
        if network.backend == NetworkBackend::Vmnet {
            refs.services
                .insert(crate::network::host_service_address(old).to_string());
            for host in [
                crate::network::host_gateway_address,
                crate::network::host_service_address,
            ] {
                refs.ips.insert(host(old), host(new));
            }
        }
        by_name.insert(key.clone(), (old, new));
        network.cidr = new.to_string();
    }
    for cluster in env.spec.kubernetes.clusters.values_mut() {
        cluster.pod_cidr = replacements[&cluster.pod_cidr].1.to_string();
        cluster.service_cidr = replacements[&cluster.service_cidr].1.to_string();
    }
    for (name, vm) in &mut env.spec.vms {
        let mut guest_addresses = BTreeMap::new();
        for (i, nic) in vm.networks.iter_mut().enumerate() {
            let path = format!("$.spec.vms.{name}.networks[{i}].ip");
            let (old, new) = by_name[&nic.name];
            let ip = nic.ip.parse::<Ipv4Addr>().unwrap();
            let offset = u32::from(ip) - u32::from(old.network());
            let replacement = Ipv4Addr::from(u32::from(new.network()) + offset);
            guest_addresses.insert(nic.ip.clone(), replacement);
            refs.ips.insert(ip, replacement);
            changes.push(change(path, ip, replacement));
            nic.ip = replacement.to_string();
        }
        // A Docker publish may bind to one of this VM's addresses. Only
        // translate the address; neither port belongs to the Mac.
        for (key, app) in &mut vm.containers {
            for (i, publish) in app.ports.iter_mut().enumerate() {
                let Some((bind, ports)) = publish.split_once(':') else {
                    continue;
                };
                if !ports.contains(':') || matches!(bind, "localhost" | "0.0.0.0" | "127.0.0.1") {
                    continue;
                }
                let Some(new) = guest_addresses.get(bind) else {
                    return Err(invalid(
                        format!("$.spec.vms.{name}.containers.{key}.ports[{i}]"),
                        "bind address does not belong to this VM",
                    ));
                };
                *publish = format!("{new}:{ports}");
            }
        }
    }
    Ok(())
}

fn assign_ports(
    env: &mut Environment,
    used: &mut Inventory,
    refs: &mut References,
    changes: &mut Vec<Change>,
) -> Checked<()> {
    let mut allocate = |port: u16, ingress: bool, path: String| {
        if refs.host_ports.contains_key(&port) {
            return Err(invalid(
                path,
                "ambiguous source port; another host listener uses the same port",
            ));
        }
        let new = used.allocate_port(port, ingress, &path)?;
        refs.host_ports.insert(port, new);
        changes.push(change(path, port, new));
        Ok(new)
    };
    let spec = &mut env.spec;
    let mut forwards = |ports: &mut [String], vm: Option<&str>, base: &str| -> Checked<()> {
        for (i, raw) in ports.iter_mut().enumerate() {
            let path = format!("{base}[{i}]");
            let forward = config::parse_port_forward(raw, vm)
                .map_err(|_| invalid(&path, "invalid port forward"))?;
            let new = allocate(forward.host_port, false, path)?;
            let (bind, rest) = raw
                .strip_prefix("127.0.0.1:")
                .map_or(("", raw.as_str()), |rest| ("127.0.0.1:", rest));
            let (_, target) = rest.split_once(':').unwrap();
            *raw = format!("{bind}{new}:{target}");
        }
        Ok(())
    };
    forwards(&mut spec.ports, None, "$.spec.ports")?;
    for (key, vm) in &mut spec.vms {
        forwards(&mut vm.ports, Some(key), &format!("$.spec.vms.{key}.ports"))?;
    }
    if let Some(oidc) = &mut spec.oidc {
        let port = inventory::oidc_port(&oidc.listen)?;
        let new = allocate(port, false, "$.spec.oidc.listen".into())?;
        oidc.listen = format!("127.0.0.1:{new}");
        refs.oidc = Some((port, new));
    }
    if let Some(ingress) = &mut spec.ingress {
        refs.ingress = Some((ingress.http_port, ingress.https_port));
        ingress.http_port = allocate(ingress.http_port, true, "$.spec.ingress.httpPort".into())?;
        ingress.https_port = allocate(ingress.https_port, true, "$.spec.ingress.httpsPort".into())?;
        if ingress.host_aliases {
            changes.push(change("$.spec.ingress.hostAliases", true, false));
            ingress.host_aliases = false;
        }
    }
    Ok(())
}

#[derive(Default)]
struct References {
    networks: Vec<Ipv4Net>,
    ips: BTreeMap<Ipv4Addr, Ipv4Addr>,
    host_ports: BTreeMap<u16, u16>,
    ingress: Option<(u16, u16)>,
    oidc: Option<(u16, u16)>,
    zones: BTreeSet<String>,
    names: BTreeMap<String, String>,
    services: BTreeSet<String>,
    aliases: BTreeMap<String, String>,
}

impl References {
    fn new(env: &Environment, domain: &str) -> Checked<Self> {
        let mut refs = Self::default();
        let spec = &env.spec;
        // The resolver uses spec.project even when ingress has a custom zone.
        refs.zones
            .insert(format!("{}.vz.test", spec.project.to_ascii_lowercase()));
        refs.zones.insert(spec.domain.clone());
        for zone in &refs.zones {
            for (name, vm) in &spec.vms {
                for nic in &vm.networks {
                    let mut add = |name: &str| {
                        refs.names.insert(
                            format!("{name}.{}.{zone}", nic.name),
                            format!("{name}.{}.{domain}", nic.name),
                        );
                    };
                    add(name);
                    if spec.networks[&nic.name].backend == NetworkBackend::Docker {
                        for container in vm.containers.keys() {
                            add(container);
                        }
                    }
                }
            }
        }
        let mut add_service = |name: &str, path: String| {
            let prefix = name
                .strip_suffix(&format!(".svc.{}", spec.domain))
                .filter(|s| !s.is_empty())
                .ok_or_else(|| invalid(path, "expected a service host in the source domain"))?;
            refs.names
                .insert(name.to_owned(), format!("{prefix}.svc.{domain}"));
            refs.services.insert(name.to_owned());
            Ok(())
        };
        if let Some(ingress) = &spec.ingress {
            for (i, route) in ingress.routes.iter().enumerate() {
                let path = format!("$.spec.ingress.routes[{i}].host");
                add_service(&route.host, path.clone())?;
                if ingress.host_aliases {
                    let short = crate::ingress::short_localhost(&route.host).unwrap();
                    if refs.aliases.insert(short, route.host.clone()).is_some() {
                        return Err(invalid(path, "ambiguous .localhost alias in the source"));
                    }
                }
            }
        }
        for (name, claim) in &spec.service_claims {
            if let Some(host) = &claim.host {
                add_service(host, format!("$.spec.serviceClaims.{name}.host"))?;
            }
        }
        if spec.oidc.is_some() {
            add_service(
                &format!("auth.svc.{}", spec.domain),
                "$.spec.oidc.issuer".into(),
            )?;
        }
        Ok(refs)
    }

    fn rewrite(&self, env: &mut Environment) -> Checked<()> {
        let spec = &mut env.spec;
        if let Some(ingress) = &mut spec.ingress {
            for (i, route) in ingress.routes.iter_mut().enumerate() {
                route.host.clone_from(&self.names[&route.host]);
                let path = format!("$.spec.ingress.routes[{i}].to");
                match IngressUpstream::parse(&route.to)
                    .map_err(|_| invalid(&path, "invalid ingress upstream"))?
                {
                    IngressUpstream::Oidc { port } => {
                        let (_, new) =
                            self.oidc.filter(|(old, _)| *old == port).ok_or_else(|| {
                                invalid(&path, "upstream does not match $.spec.oidc.listen")
                            })?;
                        route.to = format!("oidc:{new}");
                    }
                    IngressUpstream::Vm { name, .. } if !spec.vms.contains_key(&name) => {
                        return Err(invalid(path, "unknown upstream VM"));
                    }
                    _ => {}
                }
            }
        }
        if let Some(oidc) = &mut spec.oidc {
            self.endpoint(&mut oidc.issuer, "$.spec.oidc.issuer", false)?;
            if let Some(issuer) = oidc.uplink.as_mut().and_then(|u| u.issuer.as_mut()) {
                self.endpoint(issuer, "$.spec.oidc.uplink.issuer", true)?;
            }
        }
        self.endpoint(
            &mut spec.dns.forward.upstream,
            "$.spec.dns.forward.upstream",
            true,
        )?;
        self.endpoint(
            &mut spec.resilience.network.egress_probe.url,
            "$.spec.resilience.network.egressProbe.url",
            true,
        )?;
        for (i, probe) in spec.observability.probes.iter_mut().enumerate() {
            self.endpoint(
                &mut probe.target,
                &format!("$.spec.observability.probes[{i}].target"),
                probe.from == "host",
            )?;
        }
        let sources = &mut spec.observability.data_sources;
        for (kind, db) in [
            ("postgres", &mut sources.postgres),
            ("mysql", &mut sources.mysql),
        ] {
            if let Some(db) = db {
                for (name, entry) in &mut db.entries {
                    self.data_source(
                        &mut entry.host,
                        &mut entry.port,
                        &format!("$.spec.observability.dataSources.{kind}.entries.{name}.host"),
                    )?;
                }
            }
        }
        if let Some(nats) = &mut sources.nats {
            for (name, entry) in &mut nats.entries {
                self.data_source(
                    &mut entry.host,
                    &mut entry.port,
                    &format!("$.spec.observability.dataSources.nats.entries.{name}.host"),
                )?;
            }
        }
        for (name, provider) in &mut spec.service_providers {
            for (field, endpoint) in [
                ("endpoint", &mut provider.endpoint),
                ("advertiseEndpoint", &mut provider.advertise_endpoint),
            ] {
                if let Some(raw) = endpoint {
                    self.endpoint(
                        raw,
                        &format!("$.spec.serviceProviders.{name}.{field}"),
                        false,
                    )?;
                }
            }
        }
        for (name, claim) in &mut spec.service_claims {
            if let Some(host) = &mut claim.host {
                *host = self.names[host].clone();
            }
            for (i, uri) in claim.redirect_uris.iter_mut().enumerate() {
                self.endpoint(
                    uri,
                    &format!("$.spec.serviceClaims.{name}.redirectURIs[{i}]"),
                    true,
                )?;
            }
        }
        Ok(())
    }

    fn data_source(&self, host: &mut String, port: &mut u16, path: &str) -> Checked<()> {
        let mut endpoint = format!("{host}:{port}");
        self.endpoint(&mut endpoint, path, false)?;
        let (address, number) = endpoint
            .rsplit_once(':')
            .ok_or_else(|| invalid(path, "expected host and port"))?;
        *host = address.to_owned();
        *port = number
            .parse()
            .map_err(|_| invalid(path, "invalid data source port"))?;
        Ok(())
    }

    fn endpoint(&self, value: &mut String, path: &str, on_host: bool) -> Checked<()> {
        let bad = || {
            invalid(path, "ambiguous address or sensitive URL; use a declared endpoint without credentials, query or fragment")
        };
        if value.contains(['?', '#', '@']) || value.chars().any(char::is_whitespace) {
            return Err(bad());
        }
        let (scheme, rest, default) = if let Some(rest) = value.strip_prefix("https://") {
            ("https://", rest, Some(443))
        } else if let Some(rest) = value.strip_prefix("http://") {
            ("http://", rest, Some(80))
        } else {
            ("", value.as_str(), None)
        };
        let (authority, suffix) = rest.split_at(rest.find('/').unwrap_or(rest.len()));
        let (host, explicit) = match authority.rsplit_once(':') {
            Some((host, port)) => (
                host,
                Some(
                    port.parse::<u16>()
                        .ok()
                        .filter(|p| *p != 0)
                        .ok_or_else(bad)?,
                ),
            ),
            None => (authority, None),
        };
        let key = host.trim_end_matches('.').to_ascii_lowercase();
        let canonical = self.aliases.get(&key).unwrap_or(&key);
        let mut port = explicit;
        if self.services.contains(canonical) {
            if let (Some((http, https)), Some(old)) = (self.ingress, explicit.or(default)) {
                if old != http && old != https {
                    return Err(bad());
                }
                port = Some(self.host_ports[&old]);
            }
        }
        let new_host = if let Some(name) = self.names.get(canonical) {
            name.clone()
        } else if let Ok(ip) = key.parse::<Ipv4Addr>() {
            if let Some(replacement) = self.ips.get(&ip) {
                replacement.to_string()
            } else if self.networks.iter().any(|net| net.contains(&ip)) {
                return Err(invalid(
                    path,
                    "IP in a source network has no declared attachment or host service",
                ));
            } else {
                host.to_owned()
            }
        } else if self
            .zones
            .iter()
            .any(|zone| &key == zone || key.ends_with(&format!(".{zone}")))
        {
            return Err(invalid(
                path,
                "unknown DNS name in a source zone; check the VM, network or ingress route",
            ));
        } else {
            host.to_owned()
        };
        if on_host && matches!(key.as_str(), "localhost" | "127.0.0.1") {
            if let Some(new) = explicit.or(default).and_then(|p| self.host_ports.get(&p)) {
                port = Some(*new);
            }
        }
        let port = port.map(|p| format!(":{p}")).unwrap_or_default();
        *value = format!("{scheme}{new_host}{port}{suffix}");
        Ok(())
    }
}
