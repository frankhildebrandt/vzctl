//! Loose cluster: several Macs apply the same stack config, each one manages
//! only its own VMs. This module knows which Mac this is and cuts a config
//! down to the part this Mac owns; everything behind it stays single-Mac.
use crate::config::{
    self, Environment, IngressUpstream, NetworkBackend, NetworkSpan, ObservabilityProbe,
};
use crate::exit::{EXIT_INVALID_INPUT, EXIT_OPERATION, EXIT_USAGE};
use crate::failure::Failure;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

/// Macs a stack can span: each gets one of the addresses `.3`–`.9`.
pub(crate) const MAX_HOSTS: u32 = 7;

const USAGE: &str =
    "usage: vzctl cluster init --name <name> [--force] | status [--format human|json]";

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Identity {
    name: String,
}

fn identity_path(state_dir: &Path) -> PathBuf {
    state_dir.join("cluster.json")
}

/// The name of this Mac, `None` before `vzctl cluster init`. An unreadable
/// file is an error: guessing would make this Mac's VMs look foreign.
pub(crate) fn host_name(state_dir: &Path) -> Result<Option<String>, Failure> {
    let path = identity_path(state_dir);
    let invalid = |error: String| {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("cannot read cluster name from {}: {error}", path.display()),
        )
    };
    let bytes = match fs::read(&path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(invalid(error.to_string())),
    };
    let identity: Identity =
        serde_json::from_slice(&bytes).map_err(|error| invalid(error.to_string()))?;
    if !valid_name(&identity.name) {
        return Err(invalid("invalid name".into()));
    }
    Ok(Some(identity.name))
}

/// Same rule as `spec.hosts` in the schema: one lowercase DNS label.
fn valid_name(name: &str) -> bool {
    let edge = |byte: Option<&u8>| {
        byte.is_some_and(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit())
    };
    let bytes = name.as_bytes();
    bytes.len() <= 63
        && edge(bytes.first())
        && edge(bytes.last())
        && bytes
            .iter()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || *byte == b'-')
}

/// Which VMs of a stack this Mac runs and where the others are.
#[derive(Debug)]
pub(crate) struct Ownership {
    /// Name of this Mac; `None` for a stack without `spec.hosts`.
    pub(crate) host: Option<String>,
    pub(crate) local: BTreeSet<String>,
    /// VM key → Mac.
    pub(crate) remote: BTreeMap<String, String>,
}

/// Fails if this Mac has no name or is not part of the stack: treating every
/// VM as foreign would stop them all.
pub(crate) fn ownership(environment: &Environment, state_dir: &Path) -> Result<Ownership, Failure> {
    let hosts = &environment.spec.hosts;
    if hosts.is_empty() {
        return Ok(Ownership {
            host: None,
            local: environment.spec.vms.keys().cloned().collect(),
            remote: BTreeMap::new(),
        });
    }
    let listed = hosts.join(", ");
    let Some(host) = host_name(state_dir)? else {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!(
                "stack {} spans several Macs ({listed}), but this Mac has no cluster name; \
                 run `vzctl cluster init --name <name>` first. Nothing was changed",
                environment.spec.project
            ),
        ));
    };
    if !hosts.contains(&host) {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!(
                "this Mac is {host:?}, which is not in spec.hosts ({listed}) of stack {}. \
                 Nothing was changed; `vzctl down` still stops what runs here",
                environment.spec.project
            ),
        ));
    }
    let mut local = BTreeSet::new();
    let mut remote = BTreeMap::new();
    for (name, vm) in &environment.spec.vms {
        match &vm.host {
            Some(other) if *other != host => {
                remote.insert(name.clone(), other.clone());
            }
            _ => {
                local.insert(name.clone());
            }
        }
    }
    Ok(Ownership {
        host: Some(host),
        local,
        remote,
    })
}

/// The config as this Mac sees it; unchanged for a stack without `spec.hosts`.
pub(crate) fn local_view(
    environment: Environment,
    state_dir: &Path,
) -> Result<Environment, Failure> {
    let ownership = ownership(&environment, state_dir)?;
    Ok(restrict(environment, &ownership.local))
}

/// Drops every VM outside `local` and whatever only works together with one.
/// Networks other Macs use alone go too, `span: cluster` networks stay.
///
/// Local VMs stay exactly as declared, `dependsOn` included: their spec is
/// compared with the last apply, and a difference would recreate them.
pub(crate) fn restrict(mut environment: Environment, local: &BTreeSet<String>) -> Environment {
    if environment.spec.vms.keys().all(|name| local.contains(name)) {
        return environment;
    }
    let foreign_targets = foreign_targets(&environment, local);
    let full = environment.clone();
    let attached = |keep: bool| {
        full.spec
            .vms
            .iter()
            .filter(|(name, _)| local.contains(*name) == keep)
            .flat_map(|(_, vm)| vm.networks.iter().map(|network| network.name.as_str()))
            .collect::<BTreeSet<_>>()
    };
    let routed = |keep: bool| {
        full.spec
            .vms
            .iter()
            .filter(|(name, vm)| {
                local.contains(*name) == keep && vm.roles.iter().any(|role| role == "router")
            })
            .flat_map(|(_, vm)| vm.networks.iter().map(|network| network.name.as_str()))
            .collect::<BTreeSet<_>>()
    };
    // What nobody uses stays, so it behaves as in a single-Mac stack.
    let only_elsewhere = |name: &str, here: &BTreeSet<&str>, there: &BTreeSet<&str>| {
        there.contains(name) && !here.contains(name)
    };
    let used = |keep: bool, items: fn(&config::VmConfig) -> Vec<&str>| {
        full.spec
            .vms
            .iter()
            .filter(|(name, _)| local.contains(*name) == keep)
            .flat_map(|(_, vm)| items(vm))
            .collect::<BTreeSet<_>>()
    };

    let spec = &mut environment.spec;
    spec.vms.retain(|name, _| local.contains(name));
    let (here, there) = (attached(true), attached(false));
    spec.networks.retain(|name, network| {
        network.span == NetworkSpan::Cluster || !only_elsewhere(name, &here, &there)
    });
    let images: fn(&config::VmConfig) -> Vec<&str> = |vm| vec![vm.from.as_str()];
    let (here, there) = (used(true, images), used(false, images));
    spec.images
        .retain(|name, _| !only_elsewhere(name, &here, &there));
    let mounts: fn(&config::VmConfig) -> Vec<&str> = |vm| {
        vm.mounts
            .iter()
            .map(|mount| mount.source.as_str())
            .collect()
    };
    let (here, there) = (used(true, mounts), used(false, mounts));
    spec.volumes
        .retain(|name, _| !only_elsewhere(name, &here, &there));

    spec.routes.retain(|route| local.contains(&route.via));
    let (here, there) = (routed(true), routed(false));
    spec.policies.retain(|policy| match &policy.via {
        Some(via) => local.contains(via),
        None => !only_elsewhere(&policy.network, &here, &there),
    });
    spec.ports.retain(|entry| {
        config::parse_port_forward(entry, None).is_ok_and(|forward| local.contains(&forward.vm))
    });
    if let Some(ingress) = &mut spec.ingress {
        ingress
            .routes
            .retain(|route| match IngressUpstream::parse(&route.to) {
                Ok(IngressUpstream::Vm { name, .. }) => local.contains(&name),
                _ => true,
            });
    }
    spec.observability.probes.retain(|probe| {
        (probe.from == "host" || local.contains(&probe.from))
            && !foreign_targets.contains(probe_host(probe))
    });
    environment
}

/// Names and addresses that lead to a VM on another Mac.
fn foreign_targets(environment: &Environment, local: &BTreeSet<String>) -> BTreeSet<String> {
    let spec = &environment.spec;
    let mut targets = BTreeSet::new();
    for (name, vm) in spec.vms.iter().filter(|(name, _)| !local.contains(*name)) {
        for network in &vm.networks {
            targets.insert(network.ip.clone());
            targets.insert(format!("{name}.{}.{}", network.name, spec.domain));
        }
    }
    for route in spec.ingress.iter().flat_map(|ingress| &ingress.routes) {
        if let Ok(IngressUpstream::Vm { name, .. }) = IngressUpstream::parse(&route.to) {
            if !local.contains(&name) {
                targets.insert(route.host.clone());
            }
        }
    }
    targets
}

fn probe_host(probe: &ObservabilityProbe) -> &str {
    let target = probe.target.as_str();
    let rest = target.split_once("://").map_or(target, |(_, rest)| rest);
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    authority.split(':').next().unwrap_or_default()
}

/// What does not work across Macs yet, for plan and apply output.
pub(crate) fn warnings(environment: &Environment, ownership: &Ownership) -> Vec<String> {
    if ownership.remote.is_empty() {
        return Vec::new();
    }
    let others = ownership
        .remote
        .iter()
        .map(|(vm, host)| format!("{vm} ({host})"))
        .collect::<Vec<_>>()
        .join(", ");
    let mut warnings = vec![format!(
        "VMs on other Macs are not reachable from here yet: {others}"
    )];
    let restricted = restrict(environment.clone(), &ownership.local);
    let ingress = |environment: &Environment| {
        environment
            .spec
            .ingress
            .iter()
            .map(|ingress| ingress.routes.len())
            .sum::<usize>()
    };
    let skipped = [
        (
            "ingress route(s)",
            ingress(environment) - ingress(&restricted),
        ),
        (
            "port forward(s)",
            environment.spec.ports.len() - restricted.spec.ports.len(),
        ),
    ]
    .into_iter()
    .filter(|(_, count)| *count > 0)
    .map(|(what, count)| format!("{count} {what}"))
    .collect::<Vec<_>>();
    if !skipped.is_empty() {
        warnings.push(format!(
            "skipped on this Mac because they lead to those VMs: {}",
            skipped.join(", ")
        ));
    }
    warnings
}

/// Whether a VM pair on these networks needs `span: cluster`.
pub(crate) fn needs_span(backend: NetworkBackend, span: NetworkSpan, hosts: usize) -> bool {
    backend == NetworkBackend::Vmnet && span == NetworkSpan::Local && hosts > 1
}

/// `vzctl cluster init|status`.
pub(crate) fn command(args: impl Iterator<Item = String>, state_dir: &Path) -> ExitCode {
    let mut args = args.collect::<Vec<_>>();
    let json = match args.iter().position(|arg| arg == "--format") {
        None => false,
        Some(index) => match args.get(index + 1).map(String::as_str) {
            Some(format @ ("human" | "json")) => {
                let json = format == "json";
                args.drain(index..index + 2);
                json
            }
            _ => {
                return crate::emit_command_failure(
                    false,
                    "cluster",
                    EXIT_USAGE,
                    "--format must be human or json",
                )
            }
        },
    };
    let words = args.iter().map(String::as_str).collect::<Vec<_>>();
    let (command, result) = match words.as_slice() {
        ["status"] => ("cluster.status", host_name(state_dir)),
        ["init", "--name", name] => ("cluster.init", init(state_dir, name, false).map(Some)),
        ["init", "--name", name, "--force"] | ["init", "--force", "--name", name] => {
            ("cluster.init", init(state_dir, name, true).map(Some))
        }
        _ => ("cluster", Err(Failure::new(EXIT_USAGE, USAGE))),
    };
    match result {
        Ok(name) => {
            if json {
                println!("{}", envelope(command, name.as_deref()));
            } else {
                match name {
                    Some(name) => println!("This Mac is {name}."),
                    None => println!(
                        "This Mac has no cluster name; set one with `vzctl cluster init --name <name>`."
                    ),
                }
            }
            ExitCode::SUCCESS
        }
        Err(failure) => crate::emit_command_failure(json, command, failure.code, &failure.message),
    }
}

fn envelope(command: &str, name: Option<&str>) -> Value {
    json!({
        "apiVersion": "vzctl.dev/v1",
        "command": command,
        "status": "ok",
        "exit_code": 0,
        "summary": { "name": name },
        "errors": [],
    })
}

/// Names this Mac. Renaming needs `force`, because stacks then see the VMs
/// under the old name as belonging to another Mac.
fn init(state_dir: &Path, name: &str, force: bool) -> Result<String, Failure> {
    if !valid_name(name) {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!("invalid name {name:?}: use 1-63 of a-z, 0-9 and inner hyphens"),
        ));
    }
    if !force {
        match host_name(state_dir)? {
            Some(current) if current == name => return Ok(current),
            Some(current) => {
                return Err(Failure::new(
                    EXIT_INVALID_INPUT,
                    format!(
                        "this Mac is already named {current:?}; stacks with that name in \
                         spec.hosts would treat its VMs as foreign. Rename with --force"
                    ),
                ))
            }
            None => {}
        }
    }
    let write = || -> Result<(), String> {
        fs::create_dir_all(state_dir).map_err(|error| error.to_string())?;
        let bytes = serde_json::to_vec(&Identity { name: name.into() })
            .map_err(|error| error.to_string())?;
        config::write_durable(&identity_path(state_dir), &bytes)
    };
    write().map_err(|error| Failure::new(EXIT_OPERATION, format!("save name: {error}")))?;
    Ok(name.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::validate_source;

    /// `web` and its router run on `macbook`, `db` on `studio`.
    const STACK: &str = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: shop }
spec:
  project: shop
  domain: shop.vz.test
  hosts: [macbook, studio]
  dns: { enabled: true, hostResolver: false, hostListen: "127.0.0.1:15353", forward: { enabled: true, upstream: system } }
  images:
    base: { from: ubuntu-latest, role: base }
    big: { from: debian-latest, role: base }
  networks:
    lan: { cidr: 10.90.0.0/24, mode: shared, span: cluster }
    dmz: { cidr: 10.91.0.0/24, mode: shared }
    store: { cidr: 10.92.0.0/24, mode: shared }
  routes:
    - { name: dmz-lan, from: dmz, to: lan, via: router }
  policies:
    - { name: dmz, network: dmz, forward: deny-all, allow: [] }
  ports: ["8080:web:80", "5432:db:5432"]
  ingress:
    routes:
      - { host: web.svc.shop.vz.test, to: "web:80" }
      - { host: db.svc.shop.vz.test, to: "db:80" }
  observability:
    probes:
      - { name: web, from: host, target: "http://10.90.0.10/", expect: http2xx }
      - { name: db-ip, from: web, target: "10.90.0.20:5432", expect: tcp }
      - { name: db-ingress, from: host, target: "https://db.svc.shop.vz.test/x", expect: http2xx }
      - { name: db-self, from: db, target: "127.0.0.1:5432", expect: tcp }
  vms:
    router: { host: macbook, from: base, disk: 4G, roles: [router], networks: [{ name: dmz, ip: 10.91.0.2 }, { name: lan, ip: 10.90.0.2 }] }
    web: { host: macbook, from: base, disk: 4G, dependsOn: [db], networks: [{ name: lan, ip: 10.90.0.10 }] }
    db: { host: studio, from: big, disk: 8G, networks: [{ name: lan, ip: 10.90.0.20 }, { name: store, ip: 10.92.0.20 }] }
"#;

    fn stack() -> Environment {
        validate_source(STACK).unwrap()
    }

    fn named(name: &str) -> tempfile::TempDir {
        let state = tempfile::tempdir().unwrap();
        init(state.path(), name, false).unwrap();
        state
    }

    fn keys<T>(map: &BTreeMap<String, T>) -> Vec<&str> {
        map.keys().map(String::as_str).collect()
    }

    #[test]
    fn each_mac_sees_its_own_part_of_the_stack() {
        let view = local_view(stack(), named("macbook").path()).unwrap();
        let spec = &view.spec;
        assert_eq!(keys(&spec.vms), ["router", "web"]);
        assert_eq!(keys(&spec.networks), ["dmz", "lan"]);
        assert_eq!(keys(&spec.images), ["base"]);
        assert_eq!(spec.ports, ["8080:web:80"]);
        assert_eq!(spec.routes.len(), 1);
        assert_eq!(spec.policies.len(), 1);
        assert_eq!(spec.ingress.as_ref().unwrap().routes.len(), 1);
        let probes = spec.observability.probes.iter().map(|probe| &probe.name);
        assert_eq!(probes.collect::<Vec<_>>(), ["web"]);

        let view = local_view(stack(), named("studio").path()).unwrap();
        let spec = &view.spec;
        assert_eq!(keys(&spec.vms), ["db"]);
        assert_eq!(keys(&spec.networks), ["lan", "store"]);
        assert_eq!(keys(&spec.images), ["big"]);
        assert_eq!(spec.ports, ["5432:db:5432"]);
        assert!(spec.routes.is_empty() && spec.policies.is_empty());
        let probes = spec.observability.probes.iter().map(|probe| &probe.name);
        assert_eq!(probes.collect::<Vec<_>>(), ["db-ingress", "db-self"]);
    }

    #[test]
    fn local_vms_stay_exactly_as_declared() {
        // A changed VM spec would recreate the VM with an empty disk.
        let full = stack();
        let view = local_view(full.clone(), named("macbook").path()).unwrap();
        assert_eq!(json!(view.spec.vms["web"]), json!(full.spec.vms["web"]));
    }

    #[test]
    fn a_mac_without_a_place_in_the_stack_is_refused() {
        let unnamed = tempfile::tempdir().unwrap();
        let failure = ownership(&stack(), unnamed.path()).unwrap_err();
        assert_eq!(failure.code, EXIT_INVALID_INPUT);
        assert!(failure.message.contains("cluster init"), "{failure:?}");
        let failure = ownership(&stack(), named("mini").path()).unwrap_err();
        assert!(failure.message.contains("not in spec.hosts"), "{failure:?}");
        fs::write(identity_path(unnamed.path()), "{").unwrap();
        assert!(ownership(&stack(), unnamed.path()).is_err());
    }

    #[test]
    fn a_stack_without_hosts_needs_no_name_and_is_unchanged() {
        let source = include_str!("../tests/fixtures/validate/valid-full.yaml");
        let environment = validate_source(source).unwrap();
        let before = json!(environment);
        for field in ["hosts", "host", "span"] {
            assert!(!before.to_string().contains(&format!("\"{field}\":")));
        }
        let state = tempfile::tempdir().unwrap();
        let view = local_view(environment, state.path()).unwrap();
        assert_eq!(json!(view), before);
    }

    #[test]
    fn the_name_changes_only_with_force() {
        let state = named("macbook");
        assert_eq!(init(state.path(), "macbook", false).unwrap(), "macbook");
        assert!(init(state.path(), "studio", false).is_err());
        assert_eq!(host_name(state.path()).unwrap().as_deref(), Some("macbook"));
        init(state.path(), "studio", true).unwrap();
        assert_eq!(host_name(state.path()).unwrap().as_deref(), Some("studio"));
        for invalid in ["", "-a", "a-", "Mac", "a.b", "a b", &"a".repeat(64)] {
            assert!(init(state.path(), invalid, true).is_err(), "{invalid:?}");
        }
    }

    #[test]
    fn warnings_name_what_does_not_work_yet() {
        let stack = stack();
        let ownership = ownership(&stack, named("macbook").path()).unwrap();
        let warnings = warnings(&stack, &ownership);
        assert_eq!(warnings.len(), 2);
        assert!(warnings[0].contains("db (studio)"));
        assert!(warnings[1].contains("1 ingress route(s), 1 port forward(s)"));
    }

    #[test]
    fn validation_rejects_ambiguous_shared_stacks() {
        for (from, to, expected) in [
            ("web: { host: macbook, ", "web: { ", "needs a host"),
            ("host: studio, ", "host: mini, ", "is not in spec.hosts"),
            ("[macbook, studio]", "[macbook, studio, studio]", "duplicate host"),
            ("  hosts: [macbook, studio]\n", "", "host requires spec.hosts"),
            (", span: cluster }", " }", "needs span: cluster"),
            ("ip: 10.90.0.20", "ip: 10.90.0.9", "reserved for the Macs"),
            ("10.90.0.0/24", "10.90.0.0/29", "needs /28 or larger"),
            (
                "  vms:\n",
                "  oidc: { issuer: \"https://auth.svc.shop.vz.test\" }\n  vms:\n",
                "oidc is not supported yet",
            ),
            (
                "  vms:\n",
                "  serviceProviders: { pg: { kind: postgres, via: web, endpoint: \"127.0.0.1:5432\", adminUser: a, passwordFile: x } }\n  vms:\n",
                "serviceProviders is not supported yet",
            ),
        ] {
            assert_eq!(STACK.matches(from).count(), 1, "{from}");
            let issues = validate_source(&STACK.replace(from, to)).unwrap_err();
            assert!(
                issues.iter().any(|issue| issue.message.contains(expected)),
                "{expected}: {issues:?}"
            );
        }
        // One Mac alone may keep everything local.
        let single = STACK
            .replace("[macbook, studio]", "[macbook]")
            .replace("host: studio", "host: macbook")
            .replace(", span: cluster", "");
        validate_source(&single).unwrap();
    }
}
