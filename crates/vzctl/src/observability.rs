mod activity;
#[cfg(test)]
mod activity_tests;
#[cfg(test)]
mod dns_tests;
#[cfg(test)]
mod http_tests;
use activity::skipped;
pub(crate) use activity::{validate_inventory, Activity};

use crate::config::{
    config_path, validate_path, Environment, ObservabilityProbe, ProbeExpect, ValidationIssue,
    VmConfig,
};
use crate::events::{FramePoll, FrameReader};
use crate::exit::{EXIT_CRITICAL, EXIT_DEGRADED, EXIT_INVALID_INPUT, EXIT_SUPERVISOR, EXIT_USAGE};
use crate::failure::Failure;
use crate::storage::Storage;
use serde_json::{json, Value};
use std::io::{self, BufRead, BufReader, Write};
use std::net::{IpAddr, TcpStream, ToSocketAddrs};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

const API_VERSION: &str = "vzctl.dev/v1";
pub(crate) const PROBE_TIMEOUT: Duration = Duration::from_secs(2);
/// `stack.status` reads `vz_edge.services` and `ingress_bindings` from this RPC.
const SUPERVISOR_HEALTH_METHOD: &str = "daemon.health";

pub(crate) const DNS_GUEST_PROBE_FAIL: &str = "DNS_GUEST_PROBE_FAIL";
pub(crate) const DNS_HOST_PROBE_FAIL: &str = "DNS_HOST_PROBE_FAIL";
const TCP_PROBE_FAIL: &str = "TCP_PROBE_FAIL";
const HTTP_PROBE_FAIL: &str = "HTTP_PROBE_FAIL";
pub(crate) const AGENT_DEGRADED: &str = "AGENT_DEGRADED";
pub(crate) const AGENT_EXEC_TIMEOUT: &str = "AGENT_EXEC_TIMEOUT";
pub(crate) const VM_NOT_RUNNING: &str = "VM_NOT_RUNNING";
pub(crate) const AGENT_NOT_READY: &str = "AGENT_NOT_READY";
pub(crate) const ROUTE_STATUS_AMBIGUOUS: &str = "ROUTE_STATUS_AMBIGUOUS";
pub(crate) const INGRESS_UNREACHABLE: &str = "INGRESS_UNREACHABLE";
pub(crate) const INGRESS_GATEWAY_DOWN: &str = "INGRESS_GATEWAY_DOWN";
pub(crate) const INGRESS_CADDY_BACKEND_DOWN: &str = "INGRESS_CADDY_BACKEND_DOWN";
pub(crate) const INGRESS_CADDY_ORPHAN: &str = "INGRESS_CADDY_ORPHAN";
pub(crate) const NETWORK_EGRESS_DEGRADED: &str = "NETWORK_EGRESS_DEGRADED";
pub(crate) const MOUNT_MISSING: &str = "MOUNT_MISSING";
pub(crate) const VOLUME_UNAVAILABLE: &str = "VOLUME_UNAVAILABLE";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Format {
    Human,
    Json,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Health {
    Ok,
    Degraded,
    Critical,
}

impl Health {
    fn as_str(self) -> &'static str {
        match self {
            Self::Ok => "ok",
            Self::Degraded => "degraded",
            Self::Critical => "critical",
        }
    }

    fn exit(self) -> u8 {
        match self {
            Self::Ok => 0,
            Self::Degraded => EXIT_DEGRADED,
            Self::Critical => EXIT_CRITICAL,
        }
    }

    fn raise(&mut self, other: Self) {
        let rank = |value: Self| match value {
            Self::Ok => 0,
            Self::Degraded => 1,
            Self::Critical => 2,
        };
        if rank(other) > rank(*self) {
            *self = other;
        }
    }
}

struct Warning {
    code: &'static str,
    severity: Health,
    message: String,
    vm_id: Option<String>,
    hint: String,
}

impl Warning {
    fn json(&self) -> Value {
        json!({
            "code": self.code,
            "severity": self.severity.as_str(),
            "message": self.message,
            "vm_id": self.vm_id,
            "hint": self.hint,
        })
    }
}

struct StatusOptions {
    directory: PathBuf,
    format: Format,
    verbose: bool,
}

pub(crate) fn stack_status_command(args: &[String], socket_path: &Path) -> ExitCode {
    match parse_status(args) {
        Ok(options) => emit_status(&options, socket_path),
        Err((message, code)) => {
            crate::emit_command_failure(crate::json_requested(args), "stack.status", code, &message)
        }
    }
}

pub(crate) fn status_alias(args: impl Iterator<Item = String>, socket_path: &Path) -> ExitCode {
    stack_status_command(&args.collect::<Vec<_>>(), socket_path)
}

fn parse_status(args: &[String]) -> Result<StatusOptions, (String, u8)> {
    let mut directory = PathBuf::from(".");
    let mut format = Format::Human;
    let mut verbose = false;
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "-C" | "--config" => {
                let value = args
                    .get(index + 1)
                    .ok_or_else(|| ("-C requires a path".to_string(), EXIT_USAGE))?;
                directory = PathBuf::from(value);
                index += 2;
            }
            "--format" => {
                let value = args
                    .get(index + 1)
                    .ok_or_else(|| ("--format requires human or json".to_string(), EXIT_USAGE))?;
                format = match value.as_str() {
                    "human" => Format::Human,
                    "json" => Format::Json,
                    other => {
                        return Err((
                            format!("unsupported stack status format: {other}"),
                            EXIT_USAGE,
                        ))
                    }
                };
                index += 2;
            }
            "--verbose" => {
                verbose = true;
                index += 1;
            }
            "-h" | "--help" => {
                return Err((
                    "usage: vzctl stack status [-C dir] [--format human|json] [--verbose]".into(),
                    EXIT_USAGE,
                ))
            }
            other => return Err((format!("unknown stack status option: {other}"), EXIT_USAGE)),
        }
    }
    Ok(StatusOptions {
        directory,
        format,
        verbose,
    })
}

fn emit_status(options: &StatusOptions, socket_path: &Path) -> ExitCode {
    let started = Instant::now();
    match collect_status(&options.directory, socket_path) {
        Ok(report) => {
            let envelope = report.envelope(started.elapsed(), options.verbose);
            match options.format {
                Format::Json => println!("{envelope}"),
                Format::Human => print_human(&envelope),
            }
            ExitCode::from(report.health.exit())
        }
        Err((message, code)) => {
            let envelope = json!({
                "apiVersion": API_VERSION,
                "command": "stack.status",
                "status": "fail",
                "exit_code": code,
                "summary": { "message": message },
            });
            match options.format {
                Format::Json => println!("{envelope}"),
                Format::Human => eprintln!("{message}"),
            }
            ExitCode::from(code)
        }
    }
}

struct StatusReport {
    health: Health,
    project: String,
    vms: Vec<Value>,
    stack: Value,
    warnings: Vec<Warning>,
}

impl StatusReport {
    fn envelope(&self, elapsed: Duration, verbose: bool) -> Value {
        let criticals = self
            .warnings
            .iter()
            .filter(|warning| warning.severity == Health::Critical)
            .count();
        let mut stack = self.stack.clone();
        if !verbose {
            if let Some(dns) = stack.get_mut("dns") {
                if let Some(object) = dns.as_object_mut() {
                    object.remove("raw");
                }
            }
        }
        json!({
            "apiVersion": API_VERSION,
            "command": "stack.status",
            "status": match self.health {
                Health::Ok => "ok",
                Health::Degraded => "warn",
                Health::Critical => "fail",
            },
            "exit_code": self.health.exit(),
            "summary": {
                "message": if self.health == Health::Ok && self.stack["checks"] == "skipped" {
                    format!("stack {} stopped; dependent checks skipped", self.project)
                } else {
                    format!("stack {} {}", self.project, self.health.as_str())
                },
                "health": self.health.as_str(),
                "checks": self.stack["checks"],
                "stopped_vms": self.vms.iter().filter(|vm| vm["state"] == "stopped").count(),
                "warning_count": self.warnings.len(),
                "critical_count": criticals,
                "elapsed_ms": elapsed.as_millis() as u64,
            },
            "vms": self.vms,
            "stack": stack,
            "warnings": self.warnings.iter().map(Warning::json).collect::<Vec<_>>(),
        })
    }
}

fn collect_status(directory: &Path, socket_path: &Path) -> Result<StatusReport, (String, u8)> {
    let config_file = config_path(directory);
    let environment = validate_path(&config_file)
        .map_err(|issues| (format_issues(&config_file, &issues), EXIT_INVALID_INPUT))?;
    let environment = crate::cluster::local_view(environment, &crate::state_dir())
        .map_err(|failure| (failure.message, failure.code))?;
    collect_status_from(&environment, socket_path)
}

fn collect_status_from(
    environment: &Environment,
    socket_path: &Path,
) -> Result<StatusReport, (String, u8)> {
    let project = environment.spec.project.clone();
    let runtime = crate::vm::supervisor_rpc_deadline(socket_path, "vm.list", json!({}), 3)
        .map_err(|_| {
            (
                "VM inventory unavailable; stopped state cannot be determined".into(),
                EXIT_INVALID_INPUT,
            )
        })?;
    validate_inventory(&runtime)?;
    let activity = Activity::new(environment, &runtime);
    let nets = crate::vm::supervisor_rpc_deadline(socket_path, "net.list", json!({}), 3)
        .unwrap_or(json!({ "attachments": [] }));
    let dns = crate::vm::supervisor_rpc_deadline(socket_path, "dns.status", json!({}), 3)
        .unwrap_or(json!({ "ok": false }));
    let services =
        crate::vm::supervisor_rpc_deadline(socket_path, SUPERVISOR_HEALTH_METHOD, json!({}), 3)
            .unwrap_or(json!({ "ok": false }));

    let mut health = Health::Ok;
    let mut warnings = Vec::new();
    let mut vms = Vec::new();

    if (!activity.all_stopped() || activity.host_ingress_needed())
        && dns["ok"].as_bool() != Some(true)
    {
        warnings.push(Warning {
            code: DNS_HOST_PROBE_FAIL,
            severity: Health::Critical,
            message: "host DNS listener is not healthy".into(),
            vm_id: None,
            hint: "vzctl dns install-resolver && vzctl dns install-bind-helper".into(),
        });
        health.raise(Health::Critical);
    }

    for (name, vm) in &environment.spec.vms {
        let scope = VmScope {
            environment,
            name,
            vm,
            socket_path,
        };
        vms.push(inspect_declared_vm(
            &scope,
            &runtime,
            &nets,
            &mut warnings,
            &mut health,
        ));
    }
    let declared_probes = apply_yaml_probes(
        environment,
        socket_path,
        &activity,
        &mut vms,
        &mut warnings,
        &mut health,
    );
    append_network_health(
        environment,
        &services,
        Some(&activity),
        &mut warnings,
        &mut health,
    );
    let routes = route_snapshot(
        environment,
        socket_path,
        &activity,
        &mut warnings,
        &mut health,
    );
    let ingress = ingress_snapshot(
        environment,
        socket_path,
        &services,
        &activity,
        &mut warnings,
        &mut health,
    );
    Ok(StatusReport {
        health,
        project: project.clone(),
        vms,
        stack: json!({
            "project": project,
            "stack_id": crate::reconciler::stack_id(environment),
            "oidc": {"enabled": environment.spec.oidc.as_ref().is_some_and(|oidc| oidc.enabled)},
            "checks": if activity.checks_skipped() { "skipped" } else { "evaluated" },
            "dns": if activity.all_stopped() && !activity.host_ingress_needed() { skipped(None) } else { dns_sections(&dns) },
            "probes": declared_probes,
            "routes": routes,
            "ingress": ingress,
            "services": services,
        }),
        warnings,
    })
}

/// The declared VM a health check is about.
struct VmScope<'a> {
    environment: &'a Environment,
    name: &'a str,
    vm: &'a VmConfig,
    socket_path: &'a Path,
}

fn inspect_declared_vm(
    scope: &VmScope<'_>,
    runtime: &Value,
    nets: &Value,
    warnings: &mut Vec<Warning>,
    health: &mut Health,
) -> Value {
    let VmScope {
        environment,
        name,
        vm,
        socket_path,
    } = *scope;
    let runtime_id = format!("{}/{}", environment.spec.project, name);
    let record = runtime
        .as_array()
        .into_iter()
        .flatten()
        .find(|item| item["vm_id"] == runtime_id);
    let state = record
        .map(|item| item["state"].as_str().unwrap_or("unknown"))
        .unwrap_or("stopped");
    let pid = record
        .and_then(|item| item.get("pid").cloned())
        .unwrap_or(Value::Null);
    let ips = attachment_ips(nets, &runtime_id);
    let mut agent = json!({ "state": "unavailable" });
    let mut stats = Value::Null;
    let mut probes = Vec::new();

    if state == "stopped" {
        agent = skipped(Some(name));
    } else if state != "running" {
        warnings.push(Warning {
            code: VM_NOT_RUNNING,
            severity: Health::Critical,
            message: format!("{runtime_id} is {state}"),
            vm_id: Some(runtime_id.clone()),
            hint: format!("vzctl vm start {runtime_id}"),
        });
        health.raise(Health::Critical);
    } else {
        match crate::vm::supervisor_rpc_deadline(
            socket_path,
            "vm.agent.health",
            json!({ "vm_id": runtime_id }),
            3,
        ) {
            Ok(detail) => {
                let status = detail["status"].as_str().unwrap_or("unknown");
                agent = json!({
                    "state": if status == "down" { "unavailable" } else { "ready" },
                    "health": status,
                    "health_detail": detail,
                });
                match status {
                    "ok" => {}
                    "degraded" => {
                        push_warning(
                            warnings,
                            health,
                            AGENT_DEGRADED,
                            Health::Degraded,
                            format!("{runtime_id} agent is degraded"),
                            Some(runtime_id.clone()),
                            "check vm stats / exec backlog; vzctl vm agent upgrade",
                        );
                    }
                    _ => {
                        push_warning(
                            warnings,
                            health,
                            AGENT_NOT_READY,
                            Health::Critical,
                            format!("{runtime_id} agent health is {status}"),
                            Some(runtime_id.clone()),
                            &format!("vzctl vm inspect {runtime_id}"),
                        );
                    }
                }
            }
            Err((_, message)) if message.to_ascii_lowercase().contains("timeout") => {
                push_warning(
                    warnings,
                    health,
                    AGENT_EXEC_TIMEOUT,
                    Health::Degraded,
                    format!("{runtime_id} agent RPC timed out"),
                    Some(runtime_id.clone()),
                    "vzctl vm stats; inspect exec backlog",
                );
            }
            Err((_, message)) => {
                push_warning(
                    warnings,
                    health,
                    AGENT_NOT_READY,
                    Health::Critical,
                    format!("{runtime_id} agent unavailable: {message}"),
                    Some(runtime_id.clone()),
                    &format!("vzctl vm inspect {runtime_id}"),
                );
            }
        }
        if agent["state"] == "ready" {
            stats = crate::vm::supervisor_rpc_deadline(
                socket_path,
                "vm.agent.stats",
                json!({ "vm_id": runtime_id }),
                3,
            )
            .unwrap_or(Value::Null);
            probes.extend(builtin_peer_probes(
                scope,
                &runtime_id,
                &Activity::new(environment, runtime),
                warnings,
                health,
            ));
            if !vm.mounts.is_empty() {
                if let Ok(mounts) = crate::vm::supervisor_rpc_deadline(
                    socket_path,
                    "vm.mount.list",
                    json!({ "vm_id": runtime_id }),
                    3,
                ) {
                    let present = mounts["mounts"].as_array().map(Vec::len).unwrap_or(0);
                    if present < vm.mounts.len() {
                        push_warning(
                            warnings,
                            health,
                            MOUNT_MISSING,
                            Health::Degraded,
                            format!("{runtime_id} is missing virtiofs mounts"),
                            Some(runtime_id.clone()),
                            &format!("vzctl vm mounts {runtime_id}"),
                        );
                    }
                }
            }
        }
    }

    let storage = Storage::open(&crate::state_dir());
    if let Err(failure) = storage.require_disks(&runtime_id) {
        push_warning(
            warnings,
            health,
            VOLUME_UNAVAILABLE,
            Health::Degraded,
            failure.message,
            Some(runtime_id.clone()),
            "vzctl storage status",
        );
    }

    json!({
        "id": runtime_id,
        "name": name,
        "state": state,
        "storage": storage.describe_vm(&runtime_id),
        "checks": if state == "stopped" { skipped(Some(name)) } else { json!({"status":"evaluated"}) },
        "pid": pid,
        "roles": vm.roles,
        "ips": ips,
        "agent": agent,
        "stats": stats,
        "probes": probes,
    })
}

fn push_warning(
    warnings: &mut Vec<Warning>,
    health: &mut Health,
    code: &'static str,
    severity: Health,
    message: String,
    vm_id: Option<String>,
    hint: &str,
) {
    warnings.push(Warning {
        code,
        severity,
        message,
        vm_id,
        hint: hint.to_string(),
    });
    health.raise(severity);
}

fn attachment_ips(nets: &Value, vm_id: &str) -> Vec<String> {
    nets["attachments"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|item| item["vm_id"] == vm_id)
        .filter_map(|item| item["ip"].as_str().map(str::to_string))
        .collect()
}

fn builtin_peer_probes(
    scope: &VmScope<'_>,
    runtime_id: &str,
    activity: &Activity<'_>,
    warnings: &mut Vec<Warning>,
    health: &mut Health,
) -> Vec<Value> {
    let VmScope {
        environment,
        name,
        vm,
        socket_path,
    } = *scope;
    let Some((peer_name, peer_ip, net_name)) = first_peer(environment, name, vm) else {
        return Vec::new();
    };
    let fqdn = format!(
        "{peer_name}.{net_name}.{}.vz.test",
        environment.spec.project
    );
    let target = format!("{fqdn}:22");
    if activity.stopped(&peer_name) {
        return vec![
            json!({"name":"peer-ssh", "target":target, "result":skipped(Some(&peer_name))}),
        ];
    }
    match crate::vm::supervisor_rpc_deadline(
        socket_path,
        "vm.agent.network_probe",
        json!({
            "vm_id": runtime_id,
            "target": target,
            "via": "both",
            "connect_ip": peer_ip,
            "timeout_ms": PROBE_TIMEOUT.as_millis() as u64,
        }),
        4,
    ) {
        Ok(probe) => {
            record_dns_split(&probe, runtime_id, &fqdn, &peer_ip, warnings, health);
            vec![json!({ "name": "peer-ssh", "target": target, "result": probe })]
        }
        Err((_, message)) => vec![json!({
            "name": "peer-ssh",
            "target": target,
            "error": message,
        })],
    }
}

fn first_peer(
    environment: &Environment,
    name: &str,
    vm: &VmConfig,
) -> Option<(String, String, String)> {
    let net_name = vm.networks.first()?.name.clone();
    environment.spec.vms.iter().find_map(|(other, spec)| {
        if other == name {
            return None;
        }
        let ip = spec
            .networks
            .iter()
            .find(|net| net.name == net_name)
            .map(|net| net.ip.clone())?;
        Some((other.clone(), ip, net_name.clone()))
    })
}

fn record_dns_split(
    probe: &Value,
    runtime_id: &str,
    fqdn: &str,
    ip: &str,
    warnings: &mut Vec<Warning>,
    health: &mut Health,
) {
    if probe["dns"]["ok"] != true && probe["ip"]["ok"] == true {
        push_warning(
            warnings,
            health,
            DNS_GUEST_PROBE_FAIL,
            Health::Degraded,
            format!("{runtime_id} DNS probe to {fqdn} failed; IP {ip} ok"),
            Some(runtime_id.to_string()),
            "check guest nameserver .254:53 and vzctl dns status",
        );
    }
}

fn apply_yaml_probes(
    environment: &Environment,
    socket_path: &Path,
    activity: &Activity<'_>,
    vms: &mut [Value],
    warnings: &mut Vec<Warning>,
    health: &mut Health,
) -> Vec<Value> {
    let project = &environment.spec.project;
    let mut reports = Vec::new();
    for probe in &environment.spec.observability.probes {
        let result = if let Some(vm) = activity.probe_dependency(probe) {
            skipped(Some(&vm))
        } else {
            run_declared_probe(environment, socket_path, probe)
        };
        reports.push(
            json!({"name":probe.name, "from":probe.from, "target":probe.target, "result":result}),
        );
        if probe.from != "host" {
            let runtime_id = format!("{project}/{}", probe.from);
            if let Some(vm) = vms.iter_mut().find(|vm| vm["id"] == runtime_id) {
                if let Some(list) = vm["probes"].as_array_mut() {
                    list.push(json!({
                        "name": probe.name,
                        "target": probe.target,
                        "expect": expect_name(probe.expect),
                        "result": result,
                    }));
                }
            }
        }
        let split = probe.expect == ProbeExpect::Tcp
            && result["dns"]["ok"] == false
            && result["ip"]["ok"] == true;
        if split && result["dns"]["error_stage"] != "tcp" && guest_dns_addresses(&result).is_none()
        {
            push_warning(
                warnings,
                health,
                DNS_GUEST_PROBE_FAIL,
                Health::Degraded,
                format!("probe {} DNS failed; IP ok", probe.name),
                Some(format!("{project}/{}", probe.from)),
                "guest FQDN lookup/forward is broken",
            );
        } else if split || result["ok"] == false {
            let code = match probe.expect {
                ProbeExpect::Dns if probe.from == "host" => DNS_HOST_PROBE_FAIL,
                ProbeExpect::Dns => DNS_GUEST_PROBE_FAIL,
                ProbeExpect::Tcp if result["dns"]["error_stage"] == "dns" => DNS_GUEST_PROBE_FAIL,
                ProbeExpect::Tcp => TCP_PROBE_FAIL,
                ProbeExpect::Http2xx if result["error_code"] == "dns" => DNS_GUEST_PROBE_FAIL,
                ProbeExpect::Http2xx => HTTP_PROBE_FAIL,
            };
            push_warning(
                warnings,
                health,
                code,
                Health::Degraded,
                format!("probe {} failed", probe.name),
                (probe.from != "host").then(|| format!("{project}/{}", probe.from)),
                "check target reachability and vzctl vm probe",
            );
        }
    }
    reports
}

fn expect_name(expect: ProbeExpect) -> &'static str {
    match expect {
        ProbeExpect::Tcp => "tcp",
        ProbeExpect::Http2xx => "http_2xx",
        ProbeExpect::Dns => "dns",
    }
}

fn run_declared_probe(
    environment: &Environment,
    socket_path: &Path,
    probe: &ObservabilityProbe,
) -> Value {
    probe_with(environment, probe, |params| {
        crate::vm::supervisor_rpc_deadline(socket_path, "vm.agent.network_probe", params, 4)
            .map_err(|(code, message)| Failure::new(code, message))
    })
    .unwrap_or_else(|error| json!({"ok": false, "error": error.message}))
}

/// Keep the protocol and success criteria identical for status and wait.
/// The caller controls the guest RPC budget, including any preceding DNS lookup.
pub(crate) fn probe_with(
    environment: &Environment,
    probe: &ObservabilityProbe,
    guest: impl FnOnce(Value) -> Result<Value, Failure>,
) -> Result<Value, Failure> {
    Ok(match (probe.expect, probe.from.as_str()) {
        (ProbeExpect::Tcp, "host") => host_tcp_probe(&probe.target),
        (ProbeExpect::Http2xx, "host") => {
            host_http_probe(&probe.target, PROBE_TIMEOUT, Command::output)
        }
        (ProbeExpect::Dns, "host") => host_dns_probe(&probe.target),
        (ProbeExpect::Tcp | ProbeExpect::Dns, _) => guest_connect_probe(environment, probe, guest)?,
        (ProbeExpect::Http2xx, from) => {
            let params = json!({
                "vm_id": format!("{}/{from}", environment.spec.project),
                "url": probe.target,
                "timeout_ms": PROBE_TIMEOUT.as_millis() as u64,
            });
            match guest(params)? {
                mut result @ Value::Object(_) => {
                    result["ok"] = json!(
                        result["classification"] == "online"
                            && matches!(result["status_code"].as_u64(), Some(200..=299))
                    );
                    result
                }
                _ => json!({"ok": false, "error": "invalid guest HTTP probe result"}),
            }
        }
    })
}

fn guest_connect_probe(
    environment: &Environment,
    probe: &ObservabilityProbe,
    guest: impl FnOnce(Value) -> Result<Value, Failure>,
) -> Result<Value, Failure> {
    let dns_only = probe.expect == ProbeExpect::Dns;
    // The guest's connect RPC requires a port even for via=dns.
    let target = if probe.target.contains(':') {
        probe.target.clone()
    } else {
        format!("{}:22", probe.target)
    };
    let hostname = target
        .rsplit_once(':')
        .map(|(host, _)| host)
        .unwrap_or(&target)
        .trim_matches(['[', ']']);
    let literal = hostname.parse::<IpAddr>().is_ok();
    if dns_only && (literal || probe.target.parse::<IpAddr>().is_ok()) {
        // The guest echoes literal IPs in resolved_ips without a lookup.
        return Ok(json!({"ok": false, "error": "guest DNS probe requires a hostname"}));
    }
    let mut params = json!({
        "vm_id": format!("{}/{}", environment.spec.project, probe.from),
        "target": target,
        "via": if dns_only { "dns" } else { "both" },
        "timeout_ms": PROBE_TIMEOUT.as_millis() as u64,
    });
    if !dns_only {
        if literal {
            params["connect_ip"] = json!(hostname);
        } else if let Ok(ips) = crate::dns::lookup_a_addresses(hostname) {
            if let Some(ip) = ips.into_iter().next() {
                params["connect_ip"] = json!(ip);
            }
        }
    }
    Ok(match guest(params)? {
        result if result["status"] == "skipped" => result,
        result if !result["status"].is_null() => json!({"status":"unknown","ok":false}),
        result if dns_only => match guest_dns_addresses(&result) {
            Some(ips) => json!({"ok": true, "resolved_ips": ips}),
            None => {
                let error = result["dns"]["error"]
                    .as_str()
                    .or_else(|| result["error"].as_str())
                    .unwrap_or("no valid guest DNS answers");
                json!({"ok": false, "error": error})
            }
        },
        mut value @ Value::Object(_) => {
            let ok = value["dns"]["ok"] == true || value["ip"]["ok"] == true;
            value["ok"] = json!(ok);
            value
        }
        _ => json!({"ok": false, "error": "invalid guest TCP probe result"}),
    })
}

// The DNS leg's ok flag includes a TCP dial. Only the resolved addresses
// establish that the guest lookup succeeded, even if the dial timed out.
fn guest_dns_addresses(result: &Value) -> Option<&[Value]> {
    let dns = result.get("dns").unwrap_or(result);
    let after_lookup = |stage: &Value| stage.is_null() || stage == "tcp" || stage == "timeout";
    let ips = dns
        .get("resolved_ips")
        .or_else(|| result.get("resolved_ips"))?
        .as_array()?;
    (dns.is_object()
        && result["via"] != "ip"
        && after_lookup(&dns["error_stage"])
        && after_lookup(&result["error_stage"])
        && !ips.is_empty()
        && ips
            .iter()
            .all(|ip| ip.as_str().is_some_and(|s| s.parse::<IpAddr>().is_ok())))
    .then_some(ips)
}

pub(crate) fn host_http_probe(
    url: &str,
    timeout: Duration,
    execute: impl FnOnce(&mut Command) -> io::Result<std::process::Output>,
) -> Value {
    // One direct GET. Ignore curlrc, URL globbing and proxies so the probe
    // checks the declared endpoint, including its own redirect status.
    let mut curl = Command::new("/usr/bin/curl");
    curl.args([
        "--disable",
        "--silent",
        "--show-error",
        "--globoff",
        "--noproxy",
        "*",
        "--proto",
        "=http,https",
        "--max-time",
        &timeout.as_secs_f64().to_string(),
        "--output",
        "/dev/null",
        "--write-out",
        "%{http_code}",
    ]);
    if let Some(rest) = url.strip_prefix("https://") {
        let host = rest.split([':', '/', '?', '#']).next().unwrap_or_default();
        if crate::certs::permitted_san(&host.trim_end_matches('.').to_ascii_lowercase()) {
            let ca = crate::certs::ca_cert_path(&crate::state_dir());
            if ca.is_file() {
                curl.arg("--cacert").arg(ca);
            }
        }
    }

    let mut result = json!({"from": "host", "target": url, "ok": false});
    match execute(curl.arg("--url").arg(url)) {
        Ok(output) => {
            let status = String::from_utf8_lossy(&output.stdout)
                .parse::<u16>()
                .ok()
                .filter(|code| *code != 0);
            result["status_code"] = json!(status);
            // curl can report a 2xx status even when the transfer was aborted.
            if output.status.success() {
                result["ok"] = json!(matches!(status, Some(200..=299)));
            } else {
                let stderr = String::from_utf8_lossy(&output.stderr);
                result["error"] = json!(stderr.lines().next().unwrap_or("curl request failed"));
            }
        }
        Err(error) => result["error"] = json!(format!("cannot start curl: {error}")),
    }
    result
}

fn host_tcp_probe(target: &str) -> Value {
    json!({ "ok": tcp_probe(target), "target": target, "from": "host" })
}

fn host_dns_probe(name: &str) -> Value {
    match crate::dns::lookup_a_addresses(name) {
        Ok(ips) if !ips.is_empty() => json!({ "ok": true, "resolved_ips": ips }),
        Ok(_) => json!({ "ok": false, "error": "no answers" }),
        Err(error) => json!({ "ok": false, "error": error }),
    }
}

pub(crate) fn dns_sections(dns: &Value) -> Value {
    let listeners = dns["listeners"].as_array().cloned().unwrap_or_default();
    let host_ok = listeners.iter().any(|item| {
        item.as_str()
            .is_some_and(|value| value.contains("127.0.0.1:") || value.ends_with(":15353"))
    }) && dns["ok"].as_bool() != Some(false);
    let bridge_ok = listeners.iter().any(|item| {
        item.as_str()
            .is_some_and(|value| value.contains(":53") && !value.contains(":15353"))
    });
    json!({
        "ok": dns.get("ok").cloned().unwrap_or(Value::Null),
        "host_resolver": { "ok": host_ok, "endpoint": "127.0.0.1:15353" },
        "bridge_dns": { "ok": bridge_ok, "listeners": listeners },
        "upstream": { "name": dns["upstream"], "ok": dns["upstream"].is_string() },
        "last_probe": dns.get("last_error").cloned().unwrap_or(Value::Null),
        "raw": dns,
    })
}

fn route_snapshot(
    environment: &Environment,
    socket_path: &Path,
    activity: &Activity<'_>,
    warnings: &mut Vec<Warning>,
    health: &mut Health,
) -> Value {
    route_snapshot_with(environment, Some(activity), warnings, health, |id| {
        crate::vm::supervisor_rpc_deadline(socket_path, "route.status", json!({ "router": id }), 3)
    })
}

fn route_snapshot_with(
    environment: &Environment,
    activity: Option<&Activity<'_>>,
    warnings: &mut Vec<Warning>,
    health: &mut Health,
    mut query: impl FnMut(&str) -> Result<Value, (u8, String)>,
) -> Value {
    let mut routers = Vec::new();
    for (name, vm) in &environment.spec.vms {
        if !vm.roles.iter().any(|role| role == "router") {
            continue;
        }
        let id = format!("{}/{}", environment.spec.project, name);
        if activity.is_some_and(|activity| activity.stopped(name)) {
            routers.push(json!({"vm_id":id, "status":"skipped", "reason":"vm_stopped"}));
            continue;
        }
        // Query each declared router, not unrelated projects on this host.
        let result = query(&id);
        match result {
            Ok(status) => {
                for router in status["routers"].as_array().into_iter().flatten() {
                    if router["active"].as_bool() != Some(true) {
                        push_warning(
                            warnings,
                            health,
                            ROUTE_STATUS_AMBIGUOUS,
                            Health::Degraded,
                            format!("{id} routing is not active"),
                            Some(id.clone()),
                            "vzctl route status --format json",
                        );
                    }
                    // An active deny-all policy legitimately has no allow rules.
                    routers.push(router.clone());
                }
            }
            Err((_, message)) => {
                push_warning(
                    warnings,
                    health,
                    ROUTE_STATUS_AMBIGUOUS,
                    Health::Degraded,
                    format!("{id} routing could not be checked: {message}"),
                    Some(id.clone()),
                    "vzctl route status --format json",
                );
                routers.push(json!({"vm_id":id,"error":message}));
            }
        }
    }
    json!({"routers":routers})
}

fn append_network_health(
    environment: &Environment,
    services: &Value,
    activity: Option<&Activity<'_>>,
    warnings: &mut Vec<Warning>,
    health: &mut Health,
) {
    let egress = &services["network_resilience"]["network_egress"];
    for name in environment.spec.networks.keys() {
        if activity.is_some_and(|activity| !activity.network_needed(name)) {
            continue;
        }
        let qualified = format!("{}/{}", environment.spec.project, name);
        let probe = egress.get(&qualified).or_else(|| egress.get(name));
        let Some(probe) = probe else {
            continue;
        };
        let classification = probe["classification"].as_str().unwrap_or("unknown");
        if matches!(classification, "offline" | "captive") {
            push_warning(
                warnings,
                health,
                NETWORK_EGRESS_DEGRADED,
                Health::Degraded,
                format!(
                    "network {qualified} egress {classification}: phase={}, error={}",
                    probe["phase"].as_str().unwrap_or("unknown"),
                    probe["error_code"].as_str().unwrap_or("unknown")
                ),
                None,
                "vzctl stack status --format json; vzctl doctor --format json",
            );
        }
    }
}

fn ingress_snapshot(
    environment: &Environment,
    socket_path: &Path,
    services: &Value,
    activity: &Activity<'_>,
    warnings: &mut Vec<Warning>,
    health: &mut Health,
) -> Value {
    use crate::ingress::caddy_listen_port;

    let Some(ingress) = environment.spec.ingress.as_ref() else {
        return json!({ "enabled": false });
    };
    if !ingress.enabled {
        return json!({ "enabled": false });
    }
    let mut skipped_routes = Vec::new();
    let active_routes = ingress
        .routes
        .iter()
        .filter(|route| {
            if let Some(vm) = activity.ingress_dependency(route) {
                skipped_routes.push(
                    json!({"host":route.host,"status":"skipped","reason":"vm_stopped","vm":vm}),
                );
                false
            } else {
                true
            }
        })
        .collect::<Vec<_>>();
    if active_routes.is_empty()
        && !activity.host_ingress_needed()
        && (activity.all_stopped() || !ingress.routes.is_empty())
    {
        return json!({"enabled":true,"status":"skipped","reason":"vm_stopped","skipped_routes":skipped_routes});
    }
    let bind = format!("{}:{}", ingress.bind, ingress.https_port);
    let gateway_ok = tcp_probe(&bind);
    let caddy_backend_bind = format!("{}:{}", ingress.bind, caddy_listen_port(ingress.https_port));
    let caddy_backend_ok = tcp_probe(&caddy_backend_bind);
    let project = &environment.spec.project;
    let caddy_name = format!("caddy-{project}");
    let edge = services.get("vz_edge");
    let edge_services = edge
        .and_then(|value| value.get("services"))
        .and_then(Value::as_array);
    let caddy_running = edge_services.is_some_and(|items| {
        items.iter().any(|item| {
            let name = item.get("name").and_then(Value::as_str).unwrap_or("");
            let running = item.get("running") == Some(&Value::Bool(true));
            running && (name == caddy_name || name == "caddy-shared")
        })
    });
    let ingress_bindings = json_u64(edge.and_then(|value| value.get("ingress_bindings")));
    let ingress_loopback_ok = edge
        .and_then(|value| value.get("ingress_loopback_ok"))
        .and_then(Value::as_bool)
        .unwrap_or(gateway_ok);
    let orphan_caddy = json_u64(edge.and_then(|value| value.get("ingress_orphan_caddy")));
    let mut dns_hosts = serde_json::Map::new();
    let mut dns_ok = true;
    for route in active_routes {
        match crate::vm::supervisor_rpc_deadline(
            socket_path,
            "dns.lookup",
            json!({ "name": route.host }),
            5,
        ) {
            Ok(response) => {
                let host_ips = response
                    .get("host")
                    .and_then(Value::as_array)
                    .map(|items| items.iter().filter_map(Value::as_str).collect::<Vec<_>>())
                    .unwrap_or_default();
                let route_ok = host_ips.contains(&"127.0.0.1");
                dns_ok &= route_ok;
                dns_hosts.insert(route.host.clone(), json!(host_ips));
            }
            Err((_, message)) => {
                dns_ok = false;
                dns_hosts.insert(route.host.clone(), json!({ "error": message }));
            }
        }
    }
    let ok = gateway_ok
        && caddy_backend_ok
        && caddy_running
        && dns_ok
        && ingress_loopback_ok
        && orphan_caddy == 0
        && ingress_bindings > 0;
    if !gateway_ok || !ingress_loopback_ok {
        push_warning(
            warnings,
            health,
            INGRESS_GATEWAY_DOWN,
            Health::Degraded,
            format!("host cannot reach ingress gateway {bind}"),
            None,
            "vzctl services restart edge; check vz-dns-bind and HostGatewayIngressProxy",
        );
    }
    if gateway_ok && !caddy_backend_ok {
        push_warning(
            warnings,
            health,
            INGRESS_CADDY_BACKEND_DOWN,
            Health::Degraded,
            format!("ingress gateway up but Caddy backend {caddy_backend_bind} is unreachable"),
            None,
            "vzctl apply; inspect edge runtime logs under state/runtime/edge/ingress",
        );
    }
    if !caddy_running {
        push_warning(
            warnings,
            health,
            INGRESS_UNREACHABLE,
            Health::Degraded,
            format!("ingress gateway reachable but {caddy_name} is not running"),
            None,
            "vzctl apply; inspect edge runtime logs under state/runtime/edge/ingress",
        );
    }
    if !dns_ok {
        push_warning(
            warnings,
            health,
            INGRESS_UNREACHABLE,
            Health::Degraded,
            "ingress host DNS does not resolve to 127.0.0.1".into(),
            None,
            "re-run vzctl apply ensure_ingress; check dns.host_services / ingress.ensure hosts",
        );
    }
    if ingress_bindings == 0 {
        push_warning(
            warnings,
            health,
            INGRESS_UNREACHABLE,
            Health::Degraded,
            "ingress has no active gateway bindings".into(),
            None,
            "vzctl doctor; sudo vzctl dns install-bind-helper",
        );
    }
    if orphan_caddy > 0 {
        push_warning(
            warnings,
            health,
            INGRESS_CADDY_ORPHAN,
            Health::Degraded,
            format!("found {orphan_caddy} orphan Caddy process(es) for project {project}"),
            None,
            "vzctl services restart edge; stale processes are reaped on next reconcile",
        );
    }
    json!({
        "enabled": true,
        "status": "evaluated",
        "skipped_routes": skipped_routes,
        "bind": bind,
        "ok": ok,
        "gateway_ok": gateway_ok,
        "caddy_backend_ok": caddy_backend_ok,
        "caddy_backend_bind": caddy_backend_bind,
        "caddy_running": caddy_running,
        "ingress_loopback_ok": ingress_loopback_ok,
        "ingress_orphan_caddy": orphan_caddy,
        "ingress_bindings": ingress_bindings,
        "dns_ok": dns_ok,
        "dns_hosts": Value::Object(dns_hosts),
    })
}

/// Reports whether any address of `target` accepts a TCP connection.
fn tcp_probe(target: &str) -> bool {
    target.to_socket_addrs().is_ok_and(|mut addrs| {
        addrs.any(|addr| TcpStream::connect_timeout(&addr, PROBE_TIMEOUT).is_ok())
    })
}

fn json_u64(value: Option<&Value>) -> u64 {
    let Some(value) = value else {
        return 0;
    };
    value
        .as_u64()
        .or_else(|| value.as_i64().and_then(|n| u64::try_from(n).ok()))
        .or_else(|| {
            value
                .as_f64()
                .and_then(|n| (n.is_finite() && n >= 0.0 && n == n.trunc()).then_some(n as u64))
        })
        .unwrap_or(0)
}

fn format_issues(path: &Path, issues: &[ValidationIssue]) -> String {
    let details = issues
        .iter()
        .map(|issue| format!("{}: {}", issue.path, issue.message))
        .collect::<Vec<_>>()
        .join("; ");
    format!("invalid {}: {details}", path.display())
}

fn print_human(envelope: &Value) {
    println!(
        "{}",
        envelope["summary"]["message"]
            .as_str()
            .unwrap_or("stack status")
    );
    for vm in envelope["vms"].as_array().into_iter().flatten() {
        println!(
            "  {:<24} {:<10} agent={} ips={}",
            vm["id"].as_str().unwrap_or("?"),
            vm["state"].as_str().unwrap_or("?"),
            vm["agent"]["health"].as_str().unwrap_or("-"),
            vm["ips"]
                .as_array()
                .map(|ips| ips
                    .iter()
                    .filter_map(|ip| ip.as_str())
                    .collect::<Vec<_>>()
                    .join(","))
                .filter(|value| !value.is_empty())
                .unwrap_or_else(|| "-".into())
        );
    }
    for warning in envelope["warnings"].as_array().into_iter().flatten() {
        eprintln!(
            "  [{}] {}",
            warning["code"].as_str().unwrap_or("?"),
            warning["message"].as_str().unwrap_or("")
        );
        if let Some(hint) = warning["hint"].as_str().filter(|value| !value.is_empty()) {
            eprintln!("    hint: {hint}");
        }
    }
}

pub(crate) fn doctor_stack_checks(directory: &Path, socket_path: &Path) -> Vec<crate::Check> {
    match collect_status(directory, socket_path) {
        Ok(report) if report.warnings.is_empty() => vec![crate::Check {
            id: "stack.status",
            status: crate::CheckStatus::Ok,
            message: if report.stack["checks"] == "skipped" {
                format!("stack {} stopped; dependent checks skipped", report.project)
            } else {
                format!("stack {} ok", report.project)
            },
            details: json!({ "health": "ok", "checks":report.stack["checks"] }),
        }],
        Ok(report) => report
            .warnings
            .iter()
            .map(|warning| crate::Check {
                id: match warning.code {
                    DNS_GUEST_PROBE_FAIL => "stack.dns_guest_probe_fail",
                    DNS_HOST_PROBE_FAIL => "stack.dns_host_probe_fail",
                    TCP_PROBE_FAIL => "stack.tcp_probe_fail",
                    HTTP_PROBE_FAIL => "stack.http_probe_fail",
                    AGENT_DEGRADED => "stack.agent_degraded",
                    AGENT_EXEC_TIMEOUT => "stack.agent_exec_timeout",
                    VM_NOT_RUNNING => "stack.vm_not_running",
                    AGENT_NOT_READY => "stack.agent_not_ready",
                    ROUTE_STATUS_AMBIGUOUS => "stack.route_status_ambiguous",
                    INGRESS_UNREACHABLE => "stack.ingress_unreachable",
                    INGRESS_GATEWAY_DOWN => "stack.ingress_gateway_down",
                    INGRESS_CADDY_BACKEND_DOWN => "stack.ingress_caddy_backend_down",
                    INGRESS_CADDY_ORPHAN => "stack.ingress_caddy_orphan",
                    MOUNT_MISSING => "stack.mount_missing",
                    VOLUME_UNAVAILABLE => "stack.volume_unavailable",
                    _ => "stack.warning",
                },
                status: match warning.severity {
                    Health::Ok => crate::CheckStatus::Ok,
                    Health::Degraded => crate::CheckStatus::Warn,
                    Health::Critical => crate::CheckStatus::Fail,
                },
                message: format!("{} — {}", warning.message, warning.hint),
                details: warning.json(),
            })
            .collect(),
        Err((message, _)) => vec![crate::Check {
            id: "stack.status",
            status: crate::CheckStatus::Fail,
            message,
            details: json!({}),
        }],
    }
}

pub(crate) fn stack_watch_command(args: &[String], socket_path: &Path) -> ExitCode {
    let mut directory = PathBuf::from(".");
    let mut filter = None;
    let mut interval = 5_u64;
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "-C" | "--config" => {
                let Some(value) = args.get(index + 1) else {
                    eprintln!("-C requires a path");
                    return ExitCode::from(EXIT_USAGE);
                };
                directory = PathBuf::from(value);
                index += 2;
            }
            "--filter" => {
                let Some(value) = args.get(index + 1) else {
                    eprintln!("--filter requires a glob");
                    return ExitCode::from(EXIT_USAGE);
                };
                filter = Some(value.clone());
                index += 2;
            }
            "--interval" => {
                let Some(value) = args.get(index + 1) else {
                    eprintln!("--interval requires seconds");
                    return ExitCode::from(EXIT_USAGE);
                };
                match value.parse::<u64>() {
                    Ok(parsed) if parsed > 0 => interval = parsed,
                    _ => {
                        eprintln!("--interval must be a positive integer");
                        return ExitCode::from(EXIT_INVALID_INPUT);
                    }
                }
                index += 2;
            }
            "-h" | "--help" => {
                eprintln!("usage: vzctl stack watch [-C dir] [--filter glob] [--interval sec]");
                return ExitCode::from(EXIT_USAGE);
            }
            other => {
                eprintln!("unknown stack watch option: {other}");
                return ExitCode::from(EXIT_USAGE);
            }
        }
    }
    run_watch(&directory, socket_path, filter.as_deref(), interval)
}

fn run_watch(
    directory: &Path,
    socket_path: &Path,
    filter: Option<&str>,
    interval: u64,
) -> ExitCode {
    let stop = Arc::new(AtomicBool::new(false));
    let flag = Arc::clone(&stop);
    let _ = ctrlc::set_handler(move || flag.store(true, Ordering::SeqCst));
    let mut out = io::stdout().lock();
    match watch_until(&stop, &mut out, directory, socket_path, filter, interval) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("watch output: {error}");
            ExitCode::from(EXIT_SUPERVISOR)
        }
    }
}

/// Streams status reports and supervisor events until `stop` is set or the output closes.
fn watch_until(
    stop: &AtomicBool,
    out: &mut impl Write,
    directory: &Path,
    socket_path: &Path,
    filter: Option<&str>,
    interval: u64,
) -> io::Result<()> {
    let mut last_codes = Vec::new();
    let mut last_error = None;
    let mut next_tick = Instant::now();
    let mut events = subscribe_events(socket_path);

    while !stop.load(Ordering::SeqCst) {
        if Instant::now() >= next_tick {
            match collect_status(directory, socket_path) {
                Ok(report) => {
                    write_watch_report(out, &report, filter, &last_codes)?;
                    last_codes = report.warnings.iter().map(|item| item.code).collect();
                    last_error = None;
                }
                Err((message, _)) if last_error.as_ref() != Some(&message) => {
                    eprintln!("{message}");
                    last_error = Some(message);
                }
                Err(_) => {}
            }
            next_tick = Instant::now() + Duration::from_secs(interval);
        }

        let Some(frames) = events.as_mut() else {
            std::thread::sleep(Duration::from_millis(250));
            continue;
        };
        match frames.poll() {
            Ok(FramePoll::Pending) => {}
            Ok(FramePoll::Frame(line)) => {
                let event = serde_json::from_slice::<Value>(&line).unwrap_or_default();
                if event.is_object()
                    && watch_match(filter, event["type"].as_str().unwrap_or_default())
                {
                    out.write_all(&line)?;
                    out.flush()?;
                }
            }
            Ok(FramePoll::Closed) | Err(_) => events = None,
        }
    }
    Ok(())
}

/// Writes warnings that were not part of the previous report, then the overall status.
fn write_watch_report(
    out: &mut impl Write,
    report: &StatusReport,
    filter: Option<&str>,
    last_codes: &[&str],
) -> io::Result<()> {
    let ts = chrono_like_now();
    for warning in &report.warnings {
        let event_type = format!("probe.{}", warning.code.to_ascii_lowercase());
        if watch_match(filter, &event_type) && !last_codes.contains(&warning.code) {
            writeln!(
                out,
                "{}",
                json!({
                    "v": 1,
                    "type": event_type,
                    "ts": ts,
                    "vm_id": warning.vm_id,
                    "code": warning.code,
                    "message": warning.message,
                })
            )?;
        }
    }
    if watch_match(filter, "stack.status") {
        writeln!(
            out,
            "{}",
            json!({
                "v": 1,
                "type": "stack.status",
                "ts": ts,
                "code": report.health.as_str(),
                "message": format!("stack {} {}", report.project, report.health.as_str()),
                "warnings": report.warnings.iter().map(Warning::json).collect::<Vec<_>>(),
            })
        )?;
    }
    out.flush()
}

fn subscribe_events(socket_path: &Path) -> Option<FrameReader<BufReader<UnixStream>>> {
    let mut stream = UnixStream::connect(socket_path).ok()?;
    stream
        .set_write_timeout(Some(Duration::from_secs(2)))
        .ok()?;
    let request = json!({
        "jsonrpc": "2.0",
        "method": "events.subscribe",
        "params": { "filter": Value::Null },
        "id": 1
    });
    writeln!(stream, "{request}").ok()?;
    let mut reader = BufReader::new(stream);
    let mut response = String::new();
    reader.read_line(&mut response).ok()?;
    let parsed: Value = serde_json::from_str(&response).ok()?;
    if parsed["result"]["ok"] != true {
        return None;
    }
    reader
        .get_mut()
        .set_read_timeout(Some(Duration::from_millis(250)))
        .ok()?;
    Some(FrameReader::new(reader))
}

fn watch_match(filter: Option<&str>, event_type: &str) -> bool {
    let Some(filter) = filter else {
        return true;
    };
    filter.split(',').map(str::trim).any(|pattern| {
        if let Some(prefix) = pattern.strip_suffix('*') {
            event_type.starts_with(prefix)
        } else {
            event_type == pattern
        }
    })
}

fn chrono_like_now() -> String {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default();
    format!("{}.{:03}Z", now.as_secs(), now.subsec_millis())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn health_rank_raises_to_critical() {
        let mut health = Health::Ok;
        health.raise(Health::Degraded);
        health.raise(Health::Critical);
        assert_eq!(health, Health::Critical);
        assert_eq!(health.exit(), 2);
    }

    #[test]
    fn dns_sections_split_host_and_bridge() {
        let sections = dns_sections(&json!({
            "ok": true,
            "listeners": ["127.0.0.1:15353", "10.90.0.254:53"],
            "upstream": "system",
            "last_error": Value::Null
        }));
        assert_eq!(sections["host_resolver"]["ok"], true);
        assert_eq!(sections["bridge_dns"]["ok"], true);
        assert_eq!(sections["upstream"]["name"], "system");
    }

    #[test]
    fn watch_filter_matches_prefix() {
        assert!(watch_match(
            Some("probe.*,stack.status"),
            "probe.dns_guest_probe_fail"
        ));
        assert!(!watch_match(Some("vm.*"), "stack.status"));
    }

    #[test]
    fn tcp_probe_rejects_unreachable_port() {
        assert!(!tcp_probe("127.0.0.1:1"));
    }

    #[test]
    fn tcp_probe_tries_every_resolved_address() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        assert!(tcp_probe(&format!("localhost:{port}")));
    }

    /// Accepts writes and reports a closed pipe on the first flush.
    struct ClosingOutput(Vec<u8>);

    impl Write for ClosingOutput {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            self.0.extend_from_slice(bytes);
            Ok(bytes.len())
        }

        fn flush(&mut self) -> io::Result<()> {
            Err(io::ErrorKind::BrokenPipe.into())
        }
    }

    #[test]
    fn watch_keeps_fragmented_events_and_ends_when_the_output_closes() {
        let directory = tempfile::Builder::new().tempdir_in("/tmp").unwrap();
        let socket = directory.path().join("vz.sock");
        let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        let event = "{\"v\":1,\"type\":\"vm.state\",\"data\":{\"detail\":\"Läuft\"}}\n";
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            stream.write_all(b"{\"result\":{\"ok\":true}}\n").unwrap();
            let (head, tail) = event.as_bytes().split_at(event.find('ä').unwrap() + 1);
            stream.write_all(head).unwrap();
            std::thread::sleep(Duration::from_millis(400));
            stream.write_all(tail).unwrap();
            stream
        });
        let mut output = ClosingOutput(Vec::new());
        let result = watch_until(
            &AtomicBool::new(false),
            &mut output,
            directory.path(),
            &socket,
            None,
            60,
        );
        server.join().unwrap();
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::BrokenPipe);
        assert_eq!(output.0, event.as_bytes());
    }

    #[test]
    fn caddy_listen_port_never_equals_the_public_port() {
        assert_eq!(crate::ingress::caddy_listen_port(443), 18_443);
        assert_eq!(crate::ingress::caddy_listen_port(8443), 26_443);
        assert_eq!(crate::ingress::caddy_listen_port(60_000), 42_000);
    }

    #[test]
    fn stack_status_reads_edge_children_from_daemon_health() {
        assert_eq!(SUPERVISOR_HEALTH_METHOD, "daemon.health");
    }

    #[test]
    fn ingress_accepts_shared_caddy_and_gateway_bindings() {
        let environment = status_ingress_environment();
        let services = json!({
            "ok": true,
            "vz_edge": {
                "ok": true,
                "services": [
                    {"name": "caddy-shared", "kind": "caddy", "project": "shared", "running": true}
                ],
                "ingress_bindings": 4.0,
                "ingress_loopback_ok": true,
                "ingress_orphan_caddy": 0
            }
        });
        let mut warnings = Vec::new();
        let mut health = Health::Ok;
        let snapshot = ingress_snapshot(
            &environment,
            Path::new("/tmp/vzctl-no-supervisor.sock"),
            &services,
            &Activity::new(
                &environment,
                &json!([{"vm_id":"demo/web","state":"running"}]),
            ),
            &mut warnings,
            &mut health,
        );
        assert_eq!(snapshot["caddy_running"], true);
        assert_eq!(snapshot["ingress_bindings"], 4);
        assert!(!warnings.iter().any(|warning| {
            warning.message.contains("caddy-demo is not running")
                || warning.message.contains("no active gateway bindings")
        }));
    }

    #[test]
    fn ingress_warns_when_edge_payload_omits_services_and_bindings() {
        let environment = status_ingress_environment();
        let mut warnings = Vec::new();
        let mut health = Health::Ok;
        let snapshot = ingress_snapshot(
            &environment,
            Path::new("/tmp/vzctl-no-supervisor.sock"),
            &json!({ "ok": false }),
            &Activity::new(
                &environment,
                &json!([{"vm_id":"demo/web","state":"running"}]),
            ),
            &mut warnings,
            &mut health,
        );
        assert_eq!(snapshot["caddy_running"], false);
        assert_eq!(snapshot["ingress_bindings"], 0);
        assert!(warnings
            .iter()
            .any(|warning| warning.message.contains("caddy-demo is not running")));
        assert!(warnings
            .iter()
            .any(|warning| warning.message.contains("no active gateway bindings")));
    }

    #[test]
    fn routing_is_project_scoped_and_errors_degrade_health() {
        let mut environment = status_ingress_environment();
        environment
            .spec
            .vms
            .get_mut("web")
            .unwrap()
            .roles
            .push("router".into());
        let mut warnings = Vec::new();
        let mut health = Health::Ok;
        let snapshot = route_snapshot_with(&environment, None, &mut warnings, &mut health, |id| {
            assert_eq!(id, "demo/web");
            Err((1, "no active vzctl nftables rules".into()))
        });
        assert_eq!(health, Health::Degraded);
        assert_eq!(warnings[0].vm_id.as_deref(), Some("demo/web"));
        assert_eq!(
            snapshot["routers"][0]["error"],
            "no active vzctl nftables rules"
        );
        warnings.clear();
        health = Health::Ok;
        route_snapshot_with(&environment, None, &mut warnings, &mut health, |_| {
            Ok(json!({"routers":[{"vm_id":"demo/web","active":true,"rules":[]}]}))
        });
        assert_eq!(
            health,
            Health::Ok,
            "active deny-all is a valid configuration"
        );
        assert!(warnings.is_empty());
    }

    #[test]
    fn network_egress_warnings_are_scoped_to_stack_networks() {
        let environment = status_ingress_environment();
        let services = json!({"network_resilience":{"network_egress":{
            "demo/lan":{"classification":"offline","phase":"dns","error_code":"timeout"},
            "other/lan":{"classification":"captive","phase":"http"}
        }}});
        let mut warnings = Vec::new();
        let mut health = Health::Ok;
        append_network_health(&environment, &services, None, &mut warnings, &mut health);
        assert_eq!(warnings.len(), 1);
        assert_eq!(health, Health::Degraded);
        assert!(warnings[0].message.contains("demo/lan"));
        assert!(warnings[0].message.contains("timeout"));
    }

    pub(super) fn status_ingress_environment() -> Environment {
        crate::config::validate_source(
            r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: demo }
spec:
  project: demo
  domain: demo.vz.test
  dns:
    enabled: true
    hostResolver: true
    hostListen: "127.0.0.1:15353"
    forward: { enabled: true, upstream: system }
  images:
    ubuntu-base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    lan: { cidr: 10.90.0.0/24, mode: shared }
  routes: []
  policies: []
  ingress:
    enabled: true
    httpPort: 27991
    httpsPort: 27992
    routes:
      - { host: app.svc.demo.vz.test, to: "web:80" }
  vms:
    web:
      from: ubuntu-base
      disk: 8G
      networks:
        - { name: lan, ip: 10.90.0.10 }
"#,
        )
        .unwrap()
    }
}
