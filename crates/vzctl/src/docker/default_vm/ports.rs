//! Published container ports of the default Docker VM on the Mac's loopback:
//! `docker run -p 8080:80` answers on `127.0.0.1:8080`.
use super::state_file;
use super::tunnel::Tunnel;
use crate::docker::exec::docker_command;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

/// Ports below this belong to root on macOS.
const FIRST_USER_PORT: u16 = 1024;

/// One published port as `vzctl docker default status` reports it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Port {
    pub(super) host_port: u16,
    pub(super) protocol: String,
    pub(super) container: String,
    /// Address in the guest that answers.
    pub(super) target: String,
    /// Why the Mac does not forward it; `None` when it does.
    pub(super) problem: Option<String>,
}

#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Record {
    pub(super) ports: Vec<Port>,
}

fn path(state_dir: &Path) -> PathBuf {
    state_file::path(state_dir, "ports.json")
}

pub(super) fn load(state_dir: &Path) -> Record {
    state_file::read(&path(state_dir))
}

/// Follows the containers of the connected VM until Docker stops answering;
/// then every forward is gone again.
pub(super) fn follow(tunnel: &Tunnel, state_dir: &Path) -> Result<(), String> {
    let mut forwards = Forwards {
        tunnel,
        state_dir,
        active: BTreeMap::new(),
    };
    let result = forwards.follow();
    forwards.apply(Vec::new());
    result
}

struct Forwards<'a> {
    tunnel: &'a Tunnel,
    state_dir: &'a Path,
    /// Mac port to guest address of every working forward.
    active: BTreeMap<u16, String>,
}

impl Forwards<'_> {
    /// Subscribes before the first listing, so no start is missed.
    fn follow(&mut self) -> Result<(), String> {
        let mut events = self
            .docker()?
            .args(["events", "--format", "{{.Action}}"])
            .args(["--filter", "type=container"])
            .args(["--filter", "event=start", "--filter", "event=die"])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| format!("docker events failed: {error}"))?;
        let lines = BufReader::new(events.stdout.take().expect("stdout is piped")).lines();
        let result = std::iter::once(Ok(String::new()))
            .chain(lines)
            .map_while(Result::ok)
            .try_for_each(|_| self.sync());
        let _ = events.kill();
        let _ = events.wait();
        result
    }

    fn sync(&mut self) -> Result<(), String> {
        let ids = self.output(&["ps", "-q", "--no-trunc"])?;
        let ids = ids.lines().collect::<Vec<_>>();
        if ids.is_empty() {
            self.apply(Vec::new());
            return Ok(());
        }
        let format = r#"{"name":{{json .Name}},"ports":{{json .NetworkSettings.Ports}}}"#;
        let mut inspect = vec!["inspect", "--format", format];
        inspect.extend(ids);
        let containers = self.output(&inspect)?;
        self.apply(containers.lines().flat_map(published).collect());
        Ok(())
    }

    /// Brings the forwards in line with `ports` and records the outcome.
    fn apply(&mut self, ports: Vec<Port>) {
        let mut wanted = unique(ports);
        self.active.retain(|port, target| {
            let keep = wanted
                .iter()
                .any(|w| w.problem.is_none() && w.host_port == *port && w.target == *target);
            if !keep {
                self.tunnel.cancel(*port, target);
            }
            keep
        });
        for port in wanted.iter_mut().filter(|port| port.problem.is_none()) {
            if self.active.contains_key(&port.host_port) {
                continue;
            }
            if self.tunnel.forward(port.host_port, &port.target) {
                self.active.insert(port.host_port, port.target.clone());
            } else {
                port.problem = Some("port is in use on the Mac".into());
            }
        }
        let record = Record { ports: wanted };
        if load(self.state_dir) != record {
            if let Err(error) = state_file::update(&path(self.state_dir), |r| *r = record) {
                eprintln!("warning: cannot record Docker ports: {error}");
            }
        }
    }

    /// Stdout even on failure: a container may be gone before `inspect`.
    fn output(&self, args: &[&str]) -> Result<String, String> {
        let output = self
            .docker()?
            .args(args)
            .stderr(Stdio::null())
            .output()
            .map_err(|error| format!("docker failed: {error}"))?;
        if args[0] == "ps" && !output.status.success() {
            return Err("Docker does not answer".into());
        }
        Ok(String::from_utf8_lossy(&output.stdout).into_owned())
    }

    fn docker(&self) -> Result<Command, String> {
        let mut command = docker_command()?;
        command
            .arg("--host")
            .arg(format!("unix://{}", self.tunnel.engine().display()))
            .stdin(Stdio::null());
        Ok(command)
    }
}

/// Published ports of one `docker inspect` line (`{"name", "ports"}`).
fn published(line: &str) -> Vec<Port> {
    let container: Value = serde_json::from_str(line).unwrap_or_default();
    let name = container["name"].as_str().unwrap_or_default();
    let ports = container["ports"].as_object();
    ports
        .into_iter()
        .flatten()
        .flat_map(|(key, bindings)| {
            let protocol = key.split_once('/').map_or("tcp", |(_, protocol)| protocol);
            let bindings = bindings.as_array().into_iter().flatten();
            bindings.filter_map(move |binding| {
                let host_port = binding["HostPort"].as_str()?.parse().ok()?;
                Some(Port {
                    host_port,
                    protocol: protocol.into(),
                    container: name.trim_start_matches('/').into(),
                    target: guest_address(binding["HostIp"].as_str().unwrap_or_default()),
                    problem: unsupported(host_port, protocol),
                })
            })
        })
        .collect()
}

/// A port published on every guest address also answers on its loopback.
fn guest_address(host_ip: &str) -> String {
    match host_ip {
        "" | "0.0.0.0" | "::" => "127.0.0.1".into(),
        ip if ip.contains(':') => format!("[{ip}]"),
        ip => ip.into(),
    }
}

fn unsupported(host_port: u16, protocol: &str) -> Option<String> {
    if protocol != "tcp" {
        return Some(format!("{protocol} is not forwarded"));
    }
    (host_port < FIRST_USER_PORT)
        .then(|| format!("ports below {FIRST_USER_PORT} need root on macOS"))
}

/// One entry per Mac port: IPv4 and IPv6 publish the same one twice.
fn unique(mut ports: Vec<Port>) -> Vec<Port> {
    let order = |port: &Port| (port.host_port, port.protocol.clone());
    ports.sort_by_key(order);
    ports.dedup_by_key(|port| order(port));
    ports
}

#[cfg(test)]
mod tests {
    use super::*;

    fn summary(line: &str) -> Vec<String> {
        unique(published(line))
            .into_iter()
            .map(|port| {
                let problem = port.problem.unwrap_or_else(|| "ok".into());
                format!(
                    "{}/{} {} {problem}",
                    port.host_port, port.protocol, port.target
                )
            })
            .collect()
    }

    #[test]
    fn published_ports_point_to_the_address_that_answers_in_the_guest() {
        let line = r#"{"name":"/web","ports":{
            "80/tcp":[{"HostIp":"0.0.0.0","HostPort":"8080"},{"HostIp":"::","HostPort":"8080"}],
            "5432/tcp":[{"HostIp":"127.0.0.1","HostPort":"5432"}],
            "443/tcp":[{"HostIp":"10.169.0.10","HostPort":"8443"}],
            "9000/tcp":[{"HostIp":"::1","HostPort":"9000"}],
            "6379/tcp":null}}"#;
        assert_eq!(
            summary(line),
            [
                "5432/tcp 127.0.0.1 ok",
                "8080/tcp 127.0.0.1 ok",
                "8443/tcp 10.169.0.10 ok",
                "9000/tcp [::1] ok"
            ]
        );
        assert_eq!(published(line)[0].container, "web");
    }

    #[test]
    fn ports_the_mac_cannot_forward_say_why() {
        let line = r#"{"name":"/dns","ports":{
            "53/udp":[{"HostIp":"0.0.0.0","HostPort":"5353"}],
            "80/tcp":[{"HostIp":"0.0.0.0","HostPort":"80"}]}}"#;
        assert_eq!(
            summary(line),
            [
                "80/tcp 127.0.0.1 ports below 1024 need root on macOS",
                "5353/udp 127.0.0.1 udp is not forwarded"
            ]
        );
    }

    #[test]
    fn containers_without_ports_and_broken_lines_publish_nothing() {
        for line in [r#"{"name":"/job","ports":{}}"#, r#"{"ports":null}"#, "gone"] {
            assert!(published(line).is_empty(), "{line}");
        }
    }
}
