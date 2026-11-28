//! Validation of observability, data sources and the edge stack
//! (certs, ingress, OIDC).
use super::*;
use std::collections::BTreeSet;

pub(super) fn valid_probe_url(value: &str) -> bool {
    let rest = value
        .strip_prefix("https://")
        .or_else(|| value.strip_prefix("http://"));
    let Some(rest) = rest else { return false };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    !authority.is_empty() && !authority.contains('@') && !authority.chars().any(char::is_whitespace)
}

pub(super) fn validate_observability(environment: &Environment, issues: &mut Vec<ValidationIssue>) {
    let mut names = BTreeSet::new();
    for (index, probe) in environment.spec.observability.probes.iter().enumerate() {
        let base = format!("$.spec.observability.probes[{index}]");
        if !names.insert(probe.name.as_str()) {
            issues.push(ValidationIssue::new(
                format!("{base}.name"),
                format!("duplicate probe name {:?}", probe.name),
                "semantic",
            ));
        }
        if probe.from != "host" && !environment.spec.vms.contains_key(&probe.from) {
            issues.push(ValidationIssue::new(
                format!("{base}.from"),
                format!("probe from references unknown VM {:?}", probe.from),
                "semantic",
            ));
        }
        if probe.target.contains('@')
            || probe.target.contains("://") && !valid_probe_url(&probe.target)
        {
            issues.push(ValidationIssue::new(
                format!("{base}.target"),
                "probe target must not contain credentials or secrets",
                "semantic",
            ));
        }
        match probe.expect {
            ProbeExpect::Http2xx => {
                if !valid_probe_url(&probe.target) {
                    issues.push(ValidationIssue::new(
                        format!("{base}.target"),
                        "http2xx probes require an http(s) URL without credentials",
                        "semantic",
                    ));
                }
            }
            ProbeExpect::Tcp | ProbeExpect::Dns => {
                if probe.target.contains("://") {
                    issues.push(ValidationIssue::new(
                        format!("{base}.target"),
                        "tcp/dns probes require host or host:port, not a URL",
                        "semantic",
                    ));
                }
            }
        }
    }
    validate_data_sources(environment, issues);
}

fn valid_data_source_host(host: &str) -> bool {
    if host.ends_with(".vz.test") {
        return true;
    }
    if let Ok(ip) = host.parse::<std::net::Ipv4Addr>() {
        let octets = ip.octets();
        return ip.is_loopback()
            || octets[0] == 10
            || (octets[0] == 172 && (16..=31).contains(&octets[1]))
            || (octets[0] == 192 && octets[1] == 168);
    }
    false
}

fn validate_data_sources(environment: &Environment, issues: &mut Vec<ValidationIssue>) {
    let base = "$.spec.observability.dataSources";
    let data_sources = &environment.spec.observability.data_sources;
    if data_sources.is_empty() {
        return;
    }

    if let Some(postgres) = &data_sources.postgres {
        validate_sql_data_source_type(environment, &format!("{base}.postgres"), postgres, issues);
    }
    if let Some(mysql) = &data_sources.mysql {
        validate_sql_data_source_type(environment, &format!("{base}.mysql"), mysql, issues);
    }
    if let Some(nats) = &data_sources.nats {
        validate_nats_data_source_type(environment, &format!("{base}.nats"), nats, issues);
    }
}

fn validate_sql_data_source_type(
    environment: &Environment,
    base: &str,
    type_config: &SqlDataSourceTypeConfig,
    issues: &mut Vec<ValidationIssue>,
) {
    if type_config.entries.is_empty() {
        issues.push(ValidationIssue::new(
            base,
            "data source type requires at least one entry",
            "semantic",
        ));
        return;
    }
    if !type_config.entries.contains_key(&type_config.default) {
        issues.push(ValidationIssue::new(
            format!("{base}.default"),
            format!(
                "default source {:?} is not defined in entries",
                type_config.default
            ),
            "semantic",
        ));
    }
    if !environment.spec.vms.contains_key(&type_config.via) {
        issues.push(ValidationIssue::new(
            format!("{base}.via"),
            format!("via references unknown VM {:?}", type_config.via),
            "semantic",
        ));
    }
    let mut names = BTreeSet::new();
    for (name, entry) in &type_config.entries {
        let entry_base = format!("{base}.entries.{name}");
        if !names.insert(name.as_str()) {
            issues.push(ValidationIssue::new(
                entry_base.clone(),
                format!("duplicate data source name {:?}", name),
                "semantic",
            ));
        }
        if !valid_name(name) {
            issues.push(ValidationIssue::new(
                entry_base.clone(),
                format!("invalid data source name {:?}", name),
                "semantic",
            ));
        }
        if let Some(via) = &entry.via {
            if !environment.spec.vms.contains_key(via) {
                issues.push(ValidationIssue::new(
                    format!("{entry_base}.via"),
                    format!("via references unknown VM {:?}", via),
                    "semantic",
                ));
            }
        }
        if !valid_data_source_host(&entry.host) {
            issues.push(ValidationIssue::new(
                format!("{entry_base}.host"),
                "host must end with .vz.test or be a private RFC1918 or loopback IPv4 address",
                "semantic",
            ));
        }
        if entry.database.trim().is_empty() {
            issues.push(ValidationIssue::new(
                format!("{entry_base}.database"),
                "database must not be empty",
                "semantic",
            ));
        }
        if entry.user.trim().is_empty() {
            issues.push(ValidationIssue::new(
                format!("{entry_base}.user"),
                "user must not be empty",
                "semantic",
            ));
        }
    }
}

fn validate_nats_data_source_type(
    environment: &Environment,
    base: &str,
    type_config: &NatsDataSourceTypeConfig,
    issues: &mut Vec<ValidationIssue>,
) {
    if type_config.entries.is_empty() {
        issues.push(ValidationIssue::new(
            base,
            "data source type requires at least one entry",
            "semantic",
        ));
        return;
    }
    if !type_config.entries.contains_key(&type_config.default) {
        issues.push(ValidationIssue::new(
            format!("{base}.default"),
            format!(
                "default source {:?} is not defined in entries",
                type_config.default
            ),
            "semantic",
        ));
    }
    if !environment.spec.vms.contains_key(&type_config.via) {
        issues.push(ValidationIssue::new(
            format!("{base}.via"),
            format!("via references unknown VM {:?}", type_config.via),
            "semantic",
        ));
    }
    let mut names = BTreeSet::new();
    for (name, entry) in &type_config.entries {
        let entry_base = format!("{base}.entries.{name}");
        if !names.insert(name.as_str()) {
            issues.push(ValidationIssue::new(
                entry_base.clone(),
                format!("duplicate data source name {:?}", name),
                "semantic",
            ));
        }
        if !valid_name(name) {
            issues.push(ValidationIssue::new(
                entry_base.clone(),
                format!("invalid data source name {:?}", name),
                "semantic",
            ));
        }
        if let Some(via) = &entry.via {
            if !environment.spec.vms.contains_key(via) {
                issues.push(ValidationIssue::new(
                    format!("{entry_base}.via"),
                    format!("via references unknown VM {:?}", via),
                    "semantic",
                ));
            }
        }
        if !valid_data_source_host(&entry.host) {
            issues.push(ValidationIssue::new(
                format!("{entry_base}.host"),
                "host must end with .vz.test or be a private RFC1918 or loopback IPv4 address",
                "semantic",
            ));
        }
    }
}

pub(super) fn validate_certs_ingress_oidc(
    environment: &Environment,
    issues: &mut Vec<ValidationIssue>,
) {
    let oidc_enabled = environment
        .spec
        .oidc
        .as_ref()
        .is_some_and(|oidc| oidc.enabled);
    let ingress_enabled = environment
        .spec
        .ingress
        .as_ref()
        .is_some_and(|ingress| ingress.enabled);

    if let Some(certs) = &environment.spec.certs {
        let _ = certs; // enabled + onRotate validated by schema/serde
    }

    let mut oidc_route_hosts = BTreeSet::new();
    if let Some(ingress) = &environment.spec.ingress {
        let base = "$.spec.ingress";
        if ingress.enabled {
            if ingress.bind != "127.0.0.1" {
                issues.push(ValidationIssue::new(
                    format!("{base}.bind"),
                    format!(
                        "unsupported bind address {:?}; v0.2 only allows 127.0.0.1",
                        ingress.bind
                    ),
                    "semantic",
                ));
            }
            if ingress.http_port == 0 {
                issues.push(ValidationIssue::new(
                    format!("{base}.httpPort"),
                    "httpPort must be in 1...65535",
                    "semantic",
                ));
            }
            if ingress.https_port == 0 {
                issues.push(ValidationIssue::new(
                    format!("{base}.httpsPort"),
                    "httpsPort must be in 1...65535",
                    "semantic",
                ));
            }
            if ingress.routes.is_empty() {
                issues.push(ValidationIssue::new(
                    format!("{base}.routes"),
                    "ingress.enabled requires at least one route",
                    "semantic",
                ));
            }
            let mut hosts = BTreeSet::new();
            for (index, route) in ingress.routes.iter().enumerate() {
                let route_base = format!("{base}.routes[{index}]");
                if route.host.is_empty() {
                    issues.push(ValidationIssue::new(
                        format!("{route_base}.host"),
                        "ingress route host must not be empty",
                        "semantic",
                    ));
                } else if route.host.ends_with(".localhost") {
                    issues.push(ValidationIssue::new(
                        format!("{route_base}.host"),
                        "ingress route host must not use *.localhost; use *.svc.{project}.vz.test (hostAliases publishes localhost separately)",
                        "semantic",
                    ));
                } else if let Err(message) =
                    validate_ingress_host(&route.host, &environment.spec.domain)
                {
                    issues.push(ValidationIssue::new(
                        format!("{route_base}.host"),
                        message,
                        "semantic",
                    ));
                } else if !hosts.insert(route.host.as_str()) {
                    issues.push(ValidationIssue::new(
                        format!("{route_base}.host"),
                        format!("duplicate ingress host {:?}", route.host),
                        "semantic",
                    ));
                }
                match IngressUpstream::parse(&route.to) {
                    Ok(IngressUpstream::Vm { name, .. }) => {
                        if !environment.spec.vms.contains_key(&name) {
                            issues.push(ValidationIssue::new(
                                format!("{route_base}.to"),
                                format!("ingress route references unknown VM {name:?}"),
                                "semantic",
                            ));
                        }
                    }
                    Ok(IngressUpstream::Oidc { .. }) => {
                        oidc_route_hosts.insert(route.host.clone());
                        if !oidc_enabled {
                            issues.push(ValidationIssue::new(
                                format!("{route_base}.to"),
                                "ingress oidc upstream requires spec.oidc.enabled",
                                "semantic",
                            ));
                        }
                    }
                    Err(message) => {
                        issues.push(ValidationIssue::new(
                            format!("{route_base}.to"),
                            message,
                            "semantic",
                        ));
                    }
                }
                for (req_index, req) in route.requires.iter().enumerate() {
                    if req == "oidc" && !oidc_enabled {
                        issues.push(ValidationIssue::new(
                            format!("{route_base}.requires[{req_index}]"),
                            "requires: [oidc] needs spec.oidc.enabled",
                            "semantic",
                        ));
                    } else if req != "oidc" && req != "guest-agent-v1" {
                        issues.push(ValidationIssue::new(
                            format!("{route_base}.requires[{req_index}]"),
                            format!("unsupported require {req:?}; allowed: oidc, guest-agent-v1"),
                            "semantic",
                        ));
                    }
                }
            }
        }
    }

    if let Some(oidc) = &environment.spec.oidc {
        let base = "$.spec.oidc";
        if oidc.enabled {
            if oidc.issuer.is_empty() {
                issues.push(ValidationIssue::new(
                    format!("{base}.issuer"),
                    "oidc.issuer must not be empty",
                    "semantic",
                ));
            } else {
                if oidc.issuer.contains(".localhost") {
                    issues.push(ValidationIssue::new(
                        format!("{base}.issuer"),
                        "oidc.issuer must never use *.localhost; use https://auth.svc.{project}.vz.test",
                        "semantic",
                    ));
                }
                if let Some(host) = oidc_issuer_host(&oidc.issuer) {
                    if ingress_enabled && !oidc_route_hosts.contains(host) {
                        issues.push(ValidationIssue::new(
                            format!("{base}.issuer"),
                            format!(
                                "oidc.issuer host {host:?} must match an ingress route with to: oidc:<port>"
                            ),
                            "semantic",
                        ));
                    }
                    let expected = format!("auth.svc.{}", environment.spec.domain);
                    if host != expected {
                        issues.push(ValidationIssue::new(
                            format!("{base}.issuer"),
                            format!("oidc.issuer host must be {expected:?} (got {host:?})"),
                            "semantic",
                        ));
                    }
                } else {
                    issues.push(ValidationIssue::new(
                        format!("{base}.issuer"),
                        "oidc.issuer must be an https:// URL",
                        "semantic",
                    ));
                }
            }
            if !oidc.listen.starts_with("127.0.0.1:") {
                issues.push(ValidationIssue::new(
                    format!("{base}.listen"),
                    format!("oidc.listen must bind 127.0.0.1 (got {:?})", oidc.listen),
                    "semantic",
                ));
            }
            match oidc.mode {
                OidcMode::OidcSimple => {
                    if oidc.password_file.is_some() {
                        issues.push(ValidationIssue::new(
                            format!("{base}.passwordFile"),
                            "oidc.passwordFile is not allowed with mode: oidc-simple",
                            "semantic",
                        ));
                    }
                    if oidc.uplink.is_some() {
                        issues.push(ValidationIssue::new(
                            format!("{base}.uplink"),
                            "oidc.uplink is not allowed with mode: oidc-simple",
                            "semantic",
                        ));
                    }
                    if oidc.users.is_empty() {
                        issues.push(ValidationIssue::new(
                            format!("{base}.users"),
                            "oidc.users must list at least one user when mode: oidc-simple",
                            "semantic",
                        ));
                    } else {
                        let mut seen = BTreeSet::new();
                        for (index, user) in oidc.users.iter().enumerate() {
                            let ubase = format!("{base}.users[{index}]");
                            if user.username.trim().is_empty() {
                                issues.push(ValidationIssue::new(
                                    format!("{ubase}.username"),
                                    "oidc user username must not be empty",
                                    "semantic",
                                ));
                            } else if !seen.insert(user.username.clone()) {
                                issues.push(ValidationIssue::new(
                                    format!("{ubase}.username"),
                                    format!("duplicate oidc user username {:?}", user.username),
                                    "semantic",
                                ));
                            }
                            if user.email.trim().is_empty() {
                                issues.push(ValidationIssue::new(
                                    format!("{ubase}.email"),
                                    "oidc user email must not be empty",
                                    "semantic",
                                ));
                            }
                        }
                    }
                }
                OidcMode::Embedded => {
                    if !oidc.users.is_empty() {
                        issues.push(ValidationIssue::new(
                            format!("{base}.users"),
                            "oidc.users is only valid with mode: oidc-simple",
                            "semantic",
                        ));
                    }
                    if let Some(uplink) = &oidc.uplink {
                        validate_oidc_uplink(uplink, &format!("{base}.uplink"), issues);
                    }
                }
            }
        }
    }

    for (vm_name, vm) in &environment.spec.vms {
        let vm_base = json_path_key("$.spec.vms", vm_name);
        for (index, req) in vm.requires.iter().enumerate() {
            if req == "oidc" && !oidc_enabled {
                issues.push(ValidationIssue::new(
                    format!("{vm_base}.requires[{index}]"),
                    "requires: [oidc] needs spec.oidc.enabled",
                    "semantic",
                ));
            } else if req != "oidc" && req != "guest-agent-v1" {
                issues.push(ValidationIssue::new(
                    format!("{vm_base}.requires[{index}]"),
                    format!("unsupported require {req:?}; allowed: oidc, guest-agent-v1"),
                    "semantic",
                ));
            }
        }
    }
}

fn oidc_issuer_host(issuer: &str) -> Option<&str> {
    let rest = issuer.strip_prefix("https://")?;
    let host = rest.split('/').next()?;
    let host = host.split(':').next()?;
    if host.is_empty() {
        None
    } else {
        Some(host)
    }
}

fn validate_oidc_uplink(uplink: &OidcUplink, base: &str, issues: &mut Vec<ValidationIssue>) {
    // deny_unknown_fields rejects inline clientSecret.
    if let Some(issuer) = &uplink.issuer {
        if issuer.is_empty() {
            issues.push(ValidationIssue::new(
                format!("{base}.issuer"),
                "oidc.uplink.issuer must not be empty when set",
                "semantic",
            ));
        } else if !issuer.starts_with("https://") {
            issues.push(ValidationIssue::new(
                format!("{base}.issuer"),
                "oidc.uplink.issuer must be an https:// URL",
                "semantic",
            ));
        }
    }
    if let Some(tenant) = &uplink.tenant {
        if tenant.is_empty() {
            issues.push(ValidationIssue::new(
                format!("{base}.tenant"),
                "oidc.uplink.tenant must not be empty when set",
                "semantic",
            ));
        }
    }
    if let Some(client_id) = &uplink.client_id {
        if client_id.is_empty() {
            issues.push(ValidationIssue::new(
                format!("{base}.clientID"),
                "oidc.uplink.clientID must not be empty when set",
                "semantic",
            ));
        }
    }
    if let Some(secret_file) = &uplink.client_secret_file {
        if secret_file.is_empty() {
            issues.push(ValidationIssue::new(
                format!("{base}.clientSecretFile"),
                "oidc.uplink.clientSecretFile must not be empty when set",
                "semantic",
            ));
        }
    }
}
