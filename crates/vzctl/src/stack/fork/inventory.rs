//! Read declared allocations (including stopped stacks), runtime reservations
//! and the Mac's routing and TCP tables. Never probe a port by connecting or
//! listening on it.
use super::{invalid, paths, Checked, Error, Options};
use crate::config::{self, Environment, CONFIG_FILE};
use crate::exit::EXIT_SUPERVISOR;
use crate::failure::Failure;
use crate::ingress::caddy_listen_port;
use crate::supervisor_rpc::{self, CallOptions, Timeouts};
use ipnet::Ipv4Net;
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::fs;
use std::net::{Ipv4Addr, SocketAddrV4};
use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Default)]
pub(super) struct Inventory {
    pub(super) registry_checked: bool,
    pub(super) protected: BTreeSet<PathBuf>,
    networks: Vec<Ipv4Net>,
    ports: BTreeSet<u16>,
}

impl Inventory {
    pub(super) fn read(
        source: &Environment,
        directory: &Path,
        output: &Path,
        socket: &Path,
        options: &Options,
    ) -> Checked<Self> {
        let project = options.name.as_str();
        let state = crate::state_dir();
        for root in ["vms", "projects", "runtime/oidc"] {
            if paths::exists(&state.join(root).join(project))? {
                return Err(invalid(
                    "$.spec.project",
                    "project already owns local state; choose a different --name",
                ));
            }
        }
        let mut inventory = Self::default();
        inventory.reserve(source, directory, project)?;
        let mut stacks = BTreeSet::new();
        // Another fork next to either checkout need not be registered yet.
        for parent in [directory.parent(), output.parent()]
            .into_iter()
            .flatten()
            .collect::<BTreeSet<_>>()
        {
            if !parent.is_dir() {
                continue;
            }
            let unreadable = |_| invalid("--output", "cannot inspect adjacent stack directories");
            for entry in fs::read_dir(parent).map_err(unreadable)? {
                let entry = entry.map_err(unreadable)?;
                if entry.file_type().map_err(unreadable)?.is_dir() && entry.path() != output {
                    let file = entry.path().join(CONFIG_FILE);
                    if file.is_file() {
                        stacks.insert(entry.path());
                    }
                }
            }
        }
        if paths::exists(socket)? {
            inventory.supervisor(socket, project, &mut stacks)?;
            inventory.registry_checked = true;
        } else if paths::exists(&state.join("state.sqlite"))? {
            return Err(unavailable("stacks.list"));
        }
        for stack in stacks {
            if stack == output {
                return Err(invalid(
                    "--output",
                    "directory is already registered as a stack",
                ));
            }
            if stack == directory && options.source.file_name().is_some_and(|s| s == CONFIG_FILE) {
                continue;
            }
            // Only the YAML declarations matter here. A stopped stack can
            // still own its CIDRs/ports while its external volume is absent.
            let file = stack.join(CONFIG_FILE);
            let unknown = || {
                invalid(
                    "$.spec.project",
                    format!(
                        "cannot determine allocations in {}; check that stack first",
                        file.display()
                    ),
                )
            };
            if !file.is_file() {
                return Err(unknown());
            }
            let contents = fs::read_to_string(&file).map_err(|_| unknown())?;
            let other: Environment = serde_yaml::from_str(&contents).map_err(|_| unknown())?;
            inventory.reserve(&other, &stack, project)?;
        }
        inventory.host()?;
        Ok(inventory)
    }

    fn reserve(&mut self, env: &Environment, directory: &Path, project: &str) -> Checked<()> {
        check_project(&env.spec.project, project)?;
        if env
            .spec
            .domain
            .eq_ignore_ascii_case(&format!("{project}.vz.test"))
        {
            return Err(invalid(
                "$.spec.domain",
                "domain is already in use; choose a different --name",
            ));
        }
        for (path, cidr) in cidrs(env) {
            self.networks.push(parse_cidr(&path, cidr)?);
        }
        for forward in config::collect_port_forwards(env)
            .map_err(|issues| super::validation_error(issues, "cannot determine host ports"))?
        {
            self.ports.insert(forward.host_port);
        }
        if let Some(ingress) = &env.spec.ingress {
            for port in [ingress.http_port, ingress.https_port] {
                self.ports.insert(port);
                self.ports.insert(caddy_listen_port(port));
            }
        }
        if let Some(oidc) = &env.spec.oidc {
            self.ports.insert(oidc_port(&oidc.listen)?);
        }
        if let Ok(dns) = env.spec.dns.host_listen.parse::<SocketAddrV4>() {
            self.ports.insert(dns.port());
        }
        self.protected.insert(directory.to_owned());
        let volumes = env.spec.volumes.values().map(String::as_str);
        let binds = env
            .spec
            .vms
            .values()
            .flat_map(|vm| vm.containers.values())
            .flat_map(|app| &app.volumes)
            .filter_map(|raw| raw.split_once(':').map(|(host, _)| host));
        let checkouts = env
            .spec
            .sources
            .values()
            .filter_map(|repo| repo.path.as_deref());
        self.protected.extend(
            volumes
                .chain(binds)
                .chain(checkouts)
                .filter_map(|raw| directory.join(raw).canonicalize().ok()),
        );
        Ok(())
    }

    fn supervisor(
        &mut self,
        socket: &Path,
        project: &str,
        stacks: &mut BTreeSet<PathBuf>,
    ) -> Checked<()> {
        let list = |method: &str, key: &str| -> Checked<Vec<Value>> {
            // Re-setting the timeout on each read can return EINVAL on Darwin.
            let options = CallOptions {
                max_response_bytes: Some(16 * 1024 * 1024),
                ..CallOptions::new(Timeouts::secs(5))
            };
            let mut result = supervisor_rpc::call_with(socket, method, json!({}), options)
                .map_err(|_| unavailable(method))?;
            if !key.is_empty() {
                result = result
                    .get_mut(key)
                    .ok_or_else(|| unavailable(method))?
                    .take();
            }
            match result {
                Value::Array(rows) => Ok(rows),
                _ => Err(unavailable(method)),
            }
        };
        for stack in list("stacks.list", "stacks")? {
            // Neither the registry ID nor the UI display name is a project.
            let path = stack["path"]
                .as_str()
                .map(Path::new)
                .filter(|p| p.is_absolute())
                .ok_or_else(|| unavailable("stacks.list"))?;
            stacks.insert(path.canonicalize().map_err(|_| {
                invalid(
                    "$.spec.project",
                    "cannot resolve a registered stack directory",
                )
            })?);
        }
        for network in list("net.list", "networks")? {
            if let Some(owner) = network["project"].as_str() {
                check_project(owner, project)?;
            }
            let cidr = network["cidr"]
                .as_str()
                .and_then(|v| v.parse::<Ipv4Net>().ok())
                .ok_or_else(|| unavailable("net.list"))?;
            self.networks.push(cidr.trunc());
        }
        for forward in list("port.list", "ports")? {
            if let Some(owner) = forward["project"].as_str() {
                check_project(owner, project)?;
            }
            let port = forward["host_port"]
                .as_u64()
                .and_then(|v| u16::try_from(v).ok())
                .filter(|p| *p > 0)
                .ok_or_else(|| unavailable("port.list"))?;
            self.ports.insert(port);
        }
        for vm in list("vm.list", "")? {
            let id = vm["vm_id"].as_str().ok_or_else(|| unavailable("vm.list"))?;
            check_project(id.split('/').next().unwrap(), project)?;
        }
        Ok(())
    }

    fn host(&mut self) -> Checked<()> {
        let routes = Command::new("/usr/sbin/netstat")
            .args(["-rn", "-f", "inet"])
            .output()
            .ok()
            .filter(|o| o.status.success() && !o.stdout.is_empty())
            .ok_or_else(|| invalid("$.spec.networks", "cannot read IPv4 routes with netstat"))?;
        self.networks.extend(
            String::from_utf8_lossy(&routes.stdout)
                .lines()
                .filter_map(route),
        );
        // netstat -p tcp can return success with an empty table on macOS 26.
        // lsof -Fn emits numeric endpoints and exits 1 for an empty selection.
        let listeners = Command::new("/usr/sbin/lsof")
            .args(["-nP", "-iTCP", "-sTCP:LISTEN", "-Fn"])
            .output()
            .ok()
            .filter(|o| {
                o.status.success()
                    || (o.status.code() == Some(1) && o.stderr.is_empty() && o.stdout.is_empty())
            })
            .ok_or_else(|| invalid("$.spec.ports", "cannot inspect TCP listeners with lsof"))?;
        self.ports.extend(
            String::from_utf8_lossy(&listeners.stdout)
                .lines()
                .filter_map(listener),
        );
        Ok(())
    }

    pub(super) fn allocate_network(&mut self, old: Ipv4Net, path: &str) -> Checked<Ipv4Net> {
        // Preserve the prefix. Skip a whole overlapping interval at a time,
        // even for small subnets inside a large host/VPN route.
        for block in ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"] {
            let pool: Ipv4Net = block.parse().unwrap();
            if old.prefix_len() < pool.prefix_len() {
                continue;
            }
            let mut next = pool.network();
            while pool.contains(&next) {
                let candidate = Ipv4Net::new(next, old.prefix_len()).unwrap().trunc();
                let Some(busy) = self
                    .networks
                    .iter()
                    .find(|other| overlaps(candidate, **other))
                else {
                    self.networks.push(candidate);
                    return Ok(candidate);
                };
                let end = busy.broadcast().max(candidate.broadcast());
                if end >= pool.broadcast() {
                    break;
                }
                next = Ipv4Addr::from(u32::from(end) + 1);
            }
        }
        Err(invalid(
            path,
            "no non-overlapping private IPv4 range of this size is available",
        ))
    }

    pub(super) fn allocate_port(&mut self, old: u16, ingress: bool, path: &str) -> Checked<u16> {
        let first = match old {
            80 | 443 if ingress => old + 8000,
            1024..=65534 => old + 1,
            _ => 1024,
        };
        let port = (first..=u16::MAX)
            .chain(1024..first)
            .find(|port| {
                !self.ports.contains(port)
                    && (!ingress || !self.ports.contains(&caddy_listen_port(*port)))
            })
            .ok_or_else(|| invalid(path, "no free host TCP port available"))?;
        self.ports.insert(port);
        if ingress {
            self.ports.insert(caddy_listen_port(port));
        }
        Ok(port)
    }
}

fn check_project(owner: &str, project: &str) -> Checked<()> {
    if owner.eq_ignore_ascii_case(project) {
        return Err(invalid(
            "$.spec.project",
            "project is already in use; choose a different --name",
        ));
    }
    Ok(())
}

pub(super) fn oidc_port(listen: &str) -> Checked<u16> {
    listen
        .strip_prefix("127.0.0.1:")
        .and_then(|v| v.parse().ok())
        .filter(|p| *p > 0)
        .ok_or_else(|| {
            invalid(
                "$.spec.oidc.listen",
                "expected 127.0.0.1 and a valid TCP port",
            )
        })
}

pub(super) fn cidrs(env: &Environment) -> Vec<(String, &str)> {
    let mut result = Vec::new();
    for (name, network) in &env.spec.networks {
        result.push((
            format!("$.spec.networks.{name}.cidr"),
            network.cidr.as_str(),
        ));
    }
    for (name, cluster) in &env.spec.kubernetes.clusters {
        let base = format!("$.spec.kubernetes.clusters.{name}");
        result.push((format!("{base}.podCIDR"), cluster.pod_cidr.as_str()));
        result.push((format!("{base}.serviceCIDR"), cluster.service_cidr.as_str()));
    }
    result
}

pub(super) fn parse_cidr(path: &str, raw: &str) -> Checked<Ipv4Net> {
    raw.parse::<Ipv4Net>()
        .map_err(|_| invalid(path, "invalid IPv4 range"))
}

pub(super) fn overlaps(a: Ipv4Net, b: Ipv4Net) -> bool {
    a.contains(&b.network()) || b.contains(&a.network())
}

fn unavailable(method: &str) -> Error {
    Error::Runtime(Failure::new(
        EXIT_SUPERVISOR,
        format!("cannot verify allocations via {method}; check the supervisor and retry"),
    ))
}

// macOS netstat abbreviates network destinations, e.g. 10.96/12 or 192.168.1.
fn route(line: &str) -> Option<Ipv4Net> {
    let dest = line.split_whitespace().next()?;
    let (address, prefix) = dest
        .split_once('/')
        .map_or((dest, None), |(addr, prefix)| (addr, Some(prefix)));
    let mut octets = [0; 4];
    let mut count = 0;
    for octet in address.split('.') {
        *octets.get_mut(count)? = octet.parse().ok()?;
        count += 1;
    }
    let prefix = match prefix {
        Some(mask) => mask.parse().ok()?,
        None => count as u8 * 8,
    };
    // Ignore the default route, including the two halves used by VPNs.
    (prefix > 1).then_some(Ipv4Net::new(octets.into(), prefix).ok()?.trunc())
}

fn listener(line: &str) -> Option<u16> {
    line.strip_prefix('n')?.rsplit_once(':')?.1.parse().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mac_routes_and_listener_addresses_parse_without_probes() {
        for (line, cidr) in [
            ("10/7 10.1.1.1 UGSc utun3", "10.0.0.0/7"),
            ("10.80/13  10.1.1.1 UGSc utun4", "10.80.0.0/13"),
            ("192.168.3 link#1 UCSI en0", "192.168.3.0/24"),
            ("172.16.0.25 link#1 UH en0", "172.16.0.25/32"),
        ] {
            assert_eq!(route(line).unwrap().to_string(), cidr);
        }
        assert!(route("default link#1").is_none());
        assert!(route("0/1 link#1").is_none());
        for local in ["n127.0.0.1:8080", "n*:8080", "n[::1]:8080"] {
            assert_eq!(listener(local), Some(8080));
        }
        assert_eq!(listener("p8080"), None);
    }

    #[test]
    fn exhaustion_and_wraparound_never_shrink_a_network_or_reuse_a_port() {
        let mut inventory = Inventory::default();
        for net in ["10.1.0.0/16", "172.16.0.0/12", "192.168.0.0/16"] {
            inventory.networks.push(net.parse().unwrap());
        }
        assert!(inventory
            .allocate_network("10.0.0.0/8".parse().unwrap(), "network")
            .is_err());
        inventory.ports.extend([1024, 1025, 65535]);
        assert_eq!(
            inventory.allocate_port(65535, false, "forward").unwrap(),
            1026
        );
        inventory.ports.extend(1024..=65535);
        assert!(inventory.allocate_port(8443, true, "ingress").is_err());
    }
}
