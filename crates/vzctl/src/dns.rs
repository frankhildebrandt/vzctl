use serde_json::{json, Value};
use serde_yaml::Value as YamlValue;
use std::collections::BTreeSet;
use std::fs;
use std::io;
use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Duration;

mod bind_helper;
mod resolver;
mod wire;

use crate::exit::{EXIT_DNS_QUERY, EXIT_INVALID_INPUT, EXIT_RESOLVER, EXIT_SUPERVISOR, EXIT_USAGE};
use crate::failure::Failure;
use crate::supervisor_rpc::{self, ExitPolicy, Timeouts};
use bind_helper::{bind_helper_outdated, install_bind_helper, uninstall_bind_helper};
use resolver::{install, uninstall};
use wire::{build_query, execute_query, rcode_name, transaction_id, QueryResponse, QueryType};

const API_VERSION: &str = "vzctl.dev/v1";
const DEFAULT_CONFIG: &str = "hypernetwork.config.yaml";
const DEFAULT_DNS_PORT: u16 = 15353;
pub(crate) const BIND_HELPER_LABEL: &str = "com.vzctl.dns-bind";
pub(crate) const BIND_HELPER_LIBEXEC: &str = "/usr/local/libexec/vzctl/vz-dns-bind";
pub(crate) const BIND_HELPER_MARKER: &str = "/usr/local/libexec/vzctl/dns-bind.managed";
pub(crate) const BIND_HELPER_PLIST: &str = "/Library/LaunchDaemons/com.vzctl.dns-bind.plist";
pub(crate) const BIND_HELPER_SOCKET_DEFAULT: &str = "/var/run/vzctl/dns-bind.sock";

const MANAGED_MARKER: &str = "# managed-by: vzctl";
/// Legacy catch-all reverse file. Replaced by per-CIDR reverse zone files so
/// macOS forwards external PTR queries to the regular upstream; still removed
/// on install (migration) and last-project uninstall.
const LEGACY_REVERSE_RESOLVER_DOMAIN: &str = "in-addr.arpa";
const REVERSE_SCOPE_MARKER: &str = "# scope: ipv4-reverse";
const DEFAULT_DNS_SERVER: &str = "127.0.0.1:15353";
const DNS_TIMEOUT: Duration = Duration::from_secs(2);
const DNS_HEADER_LENGTH: usize = 12;
const BIND_HELPER_SOCKET: &str = BIND_HELPER_SOCKET_DEFAULT;
const BIND_HELPER_LOG_DIR: &str = "/Library/Logs/vzctl";
const BIND_HELPER_PLIST_TEMPLATE: &str =
    include_str!("../../../daemon/launchd/com.vzctl.dns-bind.plist.template");

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Format {
    Human,
    Json,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Action {
    Install,
    Uninstall,
    InstallBindHelper,
    UninstallBindHelper,
    Query,
    Status,
}

impl Action {
    fn command(self) -> &'static str {
        match self {
            Self::Install => "dns.install-resolver",
            Self::Uninstall => "dns.uninstall-resolver",
            Self::InstallBindHelper => "dns.install-bind-helper",
            Self::UninstallBindHelper => "dns.uninstall-bind-helper",
            Self::Query => "dns.query",
            Self::Status => "dns.status",
        }
    }

    fn is_bind_helper(self) -> bool {
        matches!(self, Self::InstallBindHelper | Self::UninstallBindHelper)
    }
}

#[derive(Debug, Eq, PartialEq)]
struct Options {
    action: Action,
    project: Option<String>,
    config: PathBuf,
    config_explicit: bool,
    format: Format,
    query_name: Option<String>,
    query_type: QueryType,
    server: String,
    allow_uid: Option<u32>,
    /// Runtime network CIDRs for reverse resolver scopes (install only).
    cidrs: Vec<String>,
}

#[derive(Debug, Eq, PartialEq)]
struct Scope {
    project: String,
    owner: String,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Change {
    Installed,
    Updated,
    Unchanged,
    Removed,
    Absent,
}

impl Change {
    fn as_str(self) -> &'static str {
        match self {
            Self::Installed => "installed",
            Self::Updated => "updated",
            Self::Unchanged => "unchanged",
            Self::Removed => "removed",
            Self::Absent => "absent",
        }
    }
}

pub(crate) fn command(args: impl Iterator<Item = String>, socket_path: &Path) -> ExitCode {
    let args = args.collect::<Vec<_>>();
    let requested_format = requested_format(&args);
    let command_hint = match args.first().map(String::as_str) {
        Some("query") => "dns.query",
        Some("status") => "dns.status",
        Some("install-bind-helper") => "dns.install-bind-helper",
        Some("uninstall-bind-helper") => "dns.uninstall-bind-helper",
        _ => "dns",
    };
    let options = match parse(args.into_iter()) {
        Ok(options) => options,
        Err(failure) => {
            emit_failure(requested_format, command_hint, &failure);
            return ExitCode::from(failure.code);
        }
    };
    if options.action == Action::Query {
        return query_command(&options);
    }
    if options.action == Action::Status {
        return status_command(&options, socket_path);
    }
    if options.action.is_bind_helper() {
        let result = match options.action {
            Action::InstallBindHelper => install_bind_helper(options.allow_uid),
            Action::UninstallBindHelper => uninstall_bind_helper(),
            _ => unreachable!(),
        };
        return match result {
            Ok((path, change)) => {
                emit_bind_helper_success(options.format, options.action, &path, change);
                ExitCode::SUCCESS
            }
            Err(failure) => {
                emit_failure(options.format, options.action.command(), &failure);
                ExitCode::from(failure.code)
            }
        };
    }
    let scope = match resolve_scope(&options) {
        Ok(scope) => scope,
        Err(failure) => {
            emit_failure(options.format, options.action.command(), &failure);
            return ExitCode::from(failure.code);
        }
    };
    let resolver_dir = std::env::var_os("VZCTL_RESOLVER_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/etc/resolver"));
    let port = match dns_port() {
        Ok(port) => port,
        Err(failure) => {
            emit_failure(options.format, options.action.command(), &failure);
            return ExitCode::from(failure.code);
        }
    };
    let result = match options.action {
        Action::Install => resolve_reverse_zones(&options)
            .and_then(|zones| install(&resolver_dir, &scope, port, &zones)),
        Action::Uninstall => uninstall(&resolver_dir, &scope),
        Action::InstallBindHelper
        | Action::UninstallBindHelper
        | Action::Query
        | Action::Status => unreachable!("handled above"),
    };
    match result {
        Ok((path, change)) => {
            emit_success(options.format, options.action, &scope, &path, port, change);
            ExitCode::SUCCESS
        }
        Err(failure) => {
            emit_failure(options.format, options.action.command(), &failure);
            ExitCode::from(failure.code)
        }
    }
}

fn parse(mut args: impl Iterator<Item = String>) -> Result<Options, Failure> {
    let action = match args.next().as_deref() {
        Some("install-resolver") => Action::Install,
        Some("uninstall-resolver") => Action::Uninstall,
        Some("install-bind-helper") => Action::InstallBindHelper,
        Some("uninstall-bind-helper") => Action::UninstallBindHelper,
        Some("query") => Action::Query,
        Some("status") => Action::Status,
        _ => return Err(Failure::new(EXIT_USAGE, usage())),
    };
    let mut project = None;
    let mut config = PathBuf::from(DEFAULT_CONFIG);
    let mut config_explicit = false;
    let mut format = Format::Human;
    let mut query_name = None;
    let mut query_type = QueryType::A;
    let mut server = DEFAULT_DNS_SERVER.to_string();
    let mut allow_uid = None;
    let mut cidrs = Vec::new();
    while let Some(argument) = args.next() {
        match argument.as_str() {
            "--project" => {
                if matches!(action, Action::Query | Action::Status) || action.is_bind_helper() {
                    return Err(Failure::new(
                        EXIT_USAGE,
                        "--project is not valid for this dns command",
                    ));
                }
                let value = next_value(&mut args, "--project requires a project")?;
                if project.replace(value).is_some() {
                    return Err(Failure::new(EXIT_USAGE, "--project may only be used once"));
                }
            }
            "--config" => {
                if matches!(action, Action::Query | Action::Status) || action.is_bind_helper() {
                    return Err(Failure::new(
                        EXIT_USAGE,
                        "--config is not valid for this dns command",
                    ));
                }
                let value = next_value(&mut args, "--config requires a path")?;
                if config_explicit {
                    return Err(Failure::new(EXIT_USAGE, "--config may only be used once"));
                }
                config = PathBuf::from(value);
                config_explicit = true;
            }
            "--format" => {
                let value = next_value(&mut args, "--format requires human or json")?;
                format = match value.as_str() {
                    "human" => Format::Human,
                    "json" => Format::Json,
                    _ => {
                        return Err(Failure::new(
                            EXIT_USAGE,
                            format!("unsupported dns format: {value}"),
                        ))
                    }
                };
            }
            "--cidr" => {
                if action != Action::Install {
                    return Err(Failure::new(
                        EXIT_USAGE,
                        "--cidr is only valid for dns install-resolver",
                    ));
                }
                cidrs.push(next_value(&mut args, "--cidr requires an IPv4 CIDR")?);
            }
            "--allow-uid" => {
                if action != Action::InstallBindHelper {
                    return Err(Failure::new(
                        EXIT_USAGE,
                        "--allow-uid is only valid for dns install-bind-helper",
                    ));
                }
                let value = next_value(&mut args, "--allow-uid requires a numeric uid")?;
                let parsed = value.parse::<u32>().map_err(|_| {
                    Failure::new(EXIT_INVALID_INPUT, format!("invalid --allow-uid: {value}"))
                })?;
                if allow_uid.replace(parsed).is_some() {
                    return Err(Failure::new(
                        EXIT_USAGE,
                        "--allow-uid may only be used once",
                    ));
                }
            }
            "--type" => {
                if action != Action::Query {
                    return Err(Failure::new(
                        EXIT_USAGE,
                        "--type is only valid for dns query",
                    ));
                }
                let value = next_value(&mut args, "--type requires A, AAAA, or PTR")?;
                query_type = match value.to_ascii_uppercase().as_str() {
                    "A" => QueryType::A,
                    "AAAA" => QueryType::Aaaa,
                    "PTR" => QueryType::Ptr,
                    _ => {
                        return Err(Failure::new(
                            EXIT_INVALID_INPUT,
                            format!("unsupported DNS query type: {value}"),
                        ))
                    }
                };
            }
            "--server" => {
                if action != Action::Query {
                    return Err(Failure::new(
                        EXIT_USAGE,
                        "--server is only valid for dns query",
                    ));
                }
                server = next_value(&mut args, "--server requires an IP:port")?;
            }
            "-h" | "--help" => return Err(Failure::new(EXIT_USAGE, usage())),
            _ if action == Action::Query && !argument.starts_with('-') => {
                if query_name.replace(argument).is_some() {
                    return Err(Failure::new(
                        EXIT_USAGE,
                        "dns query accepts exactly one name",
                    ));
                }
            }
            _ => {
                return Err(Failure::new(
                    EXIT_USAGE,
                    format!("unknown dns option: {argument}"),
                ))
            }
        }
    }
    if action == Action::Query && query_name.is_none() {
        return Err(Failure::new(EXIT_USAGE, "dns query requires a name"));
    }
    Ok(Options {
        action,
        project,
        config,
        config_explicit,
        format,
        query_name,
        query_type,
        server,
        allow_uid,
        cidrs,
    })
}

fn next_value(
    args: &mut impl Iterator<Item = String>,
    message: &'static str,
) -> Result<String, Failure> {
    args.next()
        .filter(|value| !value.is_empty())
        .ok_or_else(|| Failure::new(EXIT_USAGE, message))
}

fn resolve_scope(options: &Options) -> Result<Scope, Failure> {
    let config = crate::config::config_path(&options.config);
    let config_exists = config.is_file();
    if options.config_explicit && !config_exists {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!("config does not exist: {}", options.config.display()),
        ));
    }
    let config_project = if config_exists {
        Some(project_from_config(&config)?)
    } else {
        None
    };
    if let (Some(explicit), Some(configured)) = (&options.project, &config_project) {
        if explicit != configured {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                format!(
                    "--project {explicit} does not match spec.project {configured} in {}",
                    config.display()
                ),
            ));
        }
    }
    let project = options.project.clone().or(config_project).ok_or_else(|| {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("no --project and no {DEFAULT_CONFIG}"),
        )
    })?;
    validate_project(&project)?;
    let owner = if config_exists {
        let canonical = fs::canonicalize(&config).map_err(|error| {
            Failure::new(
                EXIT_INVALID_INPUT,
                format!("cannot resolve config {}: {error}", config.display()),
            )
        })?;
        format!(
            "config-{:016x}",
            stable_hash(canonical.as_os_str().as_encoded_bytes())
        )
    } else {
        format!("project-{project}")
    };
    Ok(Scope { project, owner })
}

fn project_from_config(path: &Path) -> Result<String, Failure> {
    let text = fs::read_to_string(path).map_err(|error| {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("cannot read config {}: {error}", path.display()),
        )
    })?;
    let document: YamlValue = serde_yaml::from_str(&text).map_err(|error| {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("cannot parse config {}: {error}", path.display()),
        )
    })?;
    document
        .get("spec")
        .and_then(|spec| spec.get("project"))
        .and_then(YamlValue::as_str)
        .filter(|project| !project.is_empty())
        .map(str::to_string)
        .ok_or_else(|| {
            Failure::new(
                EXIT_INVALID_INPUT,
                format!("config {} has no spec.project", path.display()),
            )
        })
}

/// Reverse resolver zones from explicit `--cidr` flags plus the config's
/// `spec.networks.*.cidr`. Empty when neither source provides CIDRs
/// (`--project`-only installs keep any existing reverse scopes untouched).
fn resolve_reverse_zones(options: &Options) -> Result<BTreeSet<String>, Failure> {
    let mut zones = BTreeSet::new();
    for cidr in &options.cidrs {
        zones.extend(reverse_zones_for_cidr(cidr)?);
    }
    let config = crate::config::config_path(&options.config);
    if config.is_file() {
        for cidr in cidrs_from_config(&config)? {
            zones.extend(reverse_zones_for_cidr(&cidr)?);
        }
    }
    Ok(zones)
}

fn cidrs_from_config(path: &Path) -> Result<Vec<String>, Failure> {
    let text = fs::read_to_string(path).map_err(|error| {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("cannot read config {}: {error}", path.display()),
        )
    })?;
    let document: YamlValue = serde_yaml::from_str(&text).map_err(|error| {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("cannot parse config {}: {error}", path.display()),
        )
    })?;
    let networks = document
        .get("spec")
        .and_then(|spec| spec.get("networks"))
        .and_then(YamlValue::as_mapping);
    Ok(networks
        .map(|networks| {
            networks
                .values()
                .filter_map(|network| network.get("cidr"))
                .filter_map(YamlValue::as_str)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default())
}

/// Octet-aligned IPv4 reverse zones covering `cidr`, e.g. `10.0.80.0/24` →
/// `80.0.10.in-addr.arpa`. Mirrors `DNSZoneBuilder.reverseZones` in vz-edge:
/// prefixes between octet boundaries expand into multiple zones, prefixes
/// longer than /24 claim the enclosing /24 zone.
fn reverse_zones_for_cidr(cidr: &str) -> Result<Vec<String>, Failure> {
    let invalid = || {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("invalid IPv4 CIDR {cidr}; prefix must be /8 through /30"),
        )
    };
    let (address, prefix) = cidr.split_once('/').ok_or_else(invalid)?;
    let prefix: u32 = prefix.parse().map_err(|_| invalid())?;
    if !(8..=30).contains(&prefix) {
        return Err(invalid());
    }
    let octets: Vec<u8> = address
        .split('.')
        .map(str::parse)
        .collect::<Result<_, _>>()
        .map_err(|_| invalid())?;
    let [a, b, c, d]: [u8; 4] = octets.try_into().map_err(|_| invalid())?;
    let network = u32::from_be_bytes([a, b, c, d]);
    let mask = u32::MAX << (32 - prefix);
    if network & mask != network {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!("CIDR must use its network address: {cidr}"),
        ));
    }
    let zone_octets = prefix.div_ceil(8).min(3);
    let zone_bits = zone_octets * 8;
    let count = if prefix >= zone_bits {
        1
    } else {
        1u32 << (zone_bits - prefix)
    };
    let stride = 1u32 << (32 - zone_bits);
    Ok((0..count)
        .map(|index| {
            let bytes = network.wrapping_add(index * stride).to_be_bytes();
            let name = bytes[..zone_octets as usize]
                .iter()
                .rev()
                .map(u8::to_string)
                .collect::<Vec<_>>()
                .join(".");
            format!("{name}.{LEGACY_REVERSE_RESOLVER_DOMAIN}")
        })
        .collect())
}

fn validate_project(project: &str) -> Result<(), Failure> {
    let valid = project.len() <= 63
        && project
            .bytes()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
        && project
            .as_bytes()
            .first()
            .is_some_and(u8::is_ascii_alphanumeric)
        && project
            .as_bytes()
            .last()
            .is_some_and(u8::is_ascii_alphanumeric);
    if valid {
        Ok(())
    } else {
        Err(Failure::new(
            EXIT_INVALID_INPUT,
            "project must be a lowercase DNS label (a-z, 0-9, hyphen; max 63 characters)",
        ))
    }
}

fn dns_port() -> Result<u16, Failure> {
    match std::env::var("VZCTL_DNS_PORT") {
        Ok(value) => value
            .parse::<u16>()
            .ok()
            .filter(|port| *port > 0)
            .ok_or_else(|| {
                Failure::new(
                    EXIT_INVALID_INPUT,
                    format!("invalid VZCTL_DNS_PORT: {value}"),
                )
            }),
        Err(std::env::VarError::NotPresent) => Ok(DEFAULT_DNS_PORT),
        Err(error) => Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!("invalid VZCTL_DNS_PORT: {error}"),
        )),
    }
}

fn query_command(options: &Options) -> ExitCode {
    let result = execute_query(
        options
            .query_name
            .as_deref()
            .expect("query name was parsed"),
        options.query_type,
        &options.server,
    );
    match result {
        Ok(response) => {
            let exit_code = if response.rcode == 0 && !response.truncated {
                0
            } else {
                EXIT_DNS_QUERY
            };
            emit_query(options.format, &response, exit_code);
            ExitCode::from(exit_code)
        }
        Err(failure) => {
            emit_query_failure(options.format, options, &failure);
            ExitCode::from(failure.code)
        }
    }
}

fn status_command(options: &Options, socket_path: &Path) -> ExitCode {
    match dns_status(socket_path) {
        Ok(dns) => {
            let ok = dns["ok"].as_bool().unwrap_or(false);
            let exit_code = if ok { 0 } else { EXIT_SUPERVISOR };
            let listeners = dns["listeners"]
                .as_array()
                .map(|values| values.len())
                .unwrap_or(0);
            let records = dns["records"].as_u64().unwrap_or(0);
            let message = if ok {
                format!("dns ok: {listeners} listener(s), {records} record(s)")
            } else {
                format!(
                    "dns not ok: {}",
                    dns["last_error"]
                        .as_str()
                        .unwrap_or("listeners or zone unhealthy")
                )
            };
            let sections = crate::observability::dns_sections(&dns);
            let envelope = json!({
                "apiVersion": API_VERSION,
                "command": "dns.status",
                "status": if ok { "ok" } else { "fail" },
                "exit_code": exit_code,
                "summary": {
                    "message": message,
                    "ok": ok,
                },
                "dns": dns,
                "host_resolver": sections["host_resolver"],
                "bridge_dns": sections["bridge_dns"],
                "upstream": sections["upstream"],
                "last_probe": sections["last_probe"],
            });
            match options.format {
                Format::Json => println!("{envelope}"),
                Format::Human => {
                    println!("{message}");
                    println!(
                        "  host_resolver: {}",
                        if sections["host_resolver"]["ok"] == true {
                            "OK"
                        } else {
                            "FAIL"
                        }
                    );
                    println!(
                        "  bridge_dns: {}",
                        if sections["bridge_dns"]["ok"] == true {
                            "OK"
                        } else {
                            "FAIL"
                        }
                    );
                    println!("  upstream: {}", sections["upstream"]["name"]);
                    if let Some(listeners) = dns["listeners"].as_array() {
                        for listener in listeners {
                            if let Some(value) = listener.as_str() {
                                println!("  listener: {value}");
                            }
                        }
                    }
                    if let Some(error) = dns["last_error"].as_str() {
                        eprintln!("  last_error: {error}");
                    }
                }
            }
            ExitCode::from(exit_code)
        }
        Err(failure) => {
            emit_failure(options.format, "dns.status", &failure);
            ExitCode::from(failure.code)
        }
    }
}

fn dns_status(socket_path: &Path) -> Result<Value, Failure> {
    rpc(socket_path, "dns.status", json!({}))
}

const DNS_RPC: ExitPolicy = ExitPolicy::uniform(EXIT_SUPERVISOR, "supervisor rpc error");

fn rpc(socket_path: &Path, method: &str, params: Value) -> Result<Value, Failure> {
    supervisor_rpc::call(socket_path, method, params, Timeouts::secs(5))
        .map_err(|error| error.into_failure(&DNS_RPC))
}

/// Resolve A records via the host listener. Empty vec means NXDOMAIN/no answers.
pub(crate) fn lookup_a_addresses(name: &str) -> Result<Vec<String>, String> {
    match execute_query(name, QueryType::A, DEFAULT_DNS_SERVER) {
        Ok(response) if response.rcode == 0 && !response.truncated => Ok(response
            .answers
            .into_iter()
            .filter(|answer| answer.record_type == "A")
            .map(|answer| answer.data)
            .collect()),
        Ok(_) => Err(format!("host DNS lookup for {name} failed")),
        Err(failure) => Err(failure.message),
    }
}

fn emit_bind_helper_success(format: Format, action: Action, path: &Path, change: Change) {
    let message = format!("bind-helper {}: {}", change.as_str(), path.display());
    match format {
        Format::Human => println!("{message}"),
        Format::Json => println!(
            "{}",
            json!({
                "apiVersion": API_VERSION,
                "command": action.command(),
                "status": "ok",
                "exit_code": 0,
                "summary": {
                    "message": message,
                    "change": change.as_str(),
                },
                "bind_helper": {
                    "label": BIND_HELPER_LABEL,
                    "plist": path,
                    "binary": BIND_HELPER_LIBEXEC,
                    "socket": BIND_HELPER_SOCKET,
                    "managed": true,
                }
            })
        ),
    }
}

fn io_failure(operation: &str, path: &Path, error: io::Error) -> Failure {
    let sudo = if error.kind() == io::ErrorKind::PermissionDenied {
        "; run this command with sudo"
    } else {
        ""
    };
    Failure::new(
        EXIT_RESOLVER,
        format!("{operation} {}: {error}{sudo}", path.display()),
    )
}

fn emit_success(
    format: Format,
    action: Action,
    scope: &Scope,
    path: &Path,
    port: u16,
    change: Change,
) {
    let message = format!("resolver {}: {}", change.as_str(), path.display());
    match format {
        Format::Human => println!("{message}"),
        Format::Json => println!(
            "{}",
            json!({
                "apiVersion": API_VERSION,
                "command": action.command(),
                "status": "ok",
                "exit_code": 0,
                "summary": {
                    "message": message,
                    "change": change.as_str(),
                },
                "resolver": {
                    "project": scope.project,
                    "domain": format!("{}.vz.test", scope.project),
                    "path": path,
                    "nameserver": "127.0.0.1",
                    "port": port,
                    "managed": true,
                }
            })
        ),
    }
}

fn emit_query(format: Format, response: &QueryResponse, exit_code: u8) {
    match format {
        Format::Human => {
            for answer in &response.answers {
                println!(
                    "{}\t{}\t{}\t{}\t{}",
                    answer.name, answer.ttl, answer.class, answer.record_type, answer.data
                );
            }
            if response.answers.is_empty() {
                println!(
                    "{} {}: {} (no answers)",
                    response.name,
                    response.query_type.as_str(),
                    rcode_name(response.rcode)
                );
            }
            if response.rcode != 0 {
                eprintln!(
                    "DNS server {} returned {}",
                    response.server,
                    rcode_name(response.rcode)
                );
            }
        }
        Format::Json => println!("{}", query_json(response, exit_code)),
    }
}

fn emit_query_failure(format: Format, options: &Options, failure: &Failure) {
    match format {
        Format::Human => eprintln!("{}", failure.message),
        Format::Json => println!("{}", query_failure_json(options, failure)),
    }
}

fn query_failure_json(options: &Options, failure: &Failure) -> serde_json::Value {
    json!({
        "apiVersion": API_VERSION,
        "command": "dns.query",
        "status": "fail",
        "exit_code": failure.code,
        "summary": {
            "message": failure.message,
            "answers": 0,
            "rcode": serde_json::Value::Null,
        },
        "query": {
            "name": options.query_name,
            "type": options.query_type.as_str(),
            "server": options.server,
        },
        "rcode": serde_json::Value::Null,
        "rcode_code": serde_json::Value::Null,
        "authoritative": false,
        "truncated": false,
        "answers": [],
    })
}

fn query_json(response: &QueryResponse, exit_code: u8) -> serde_json::Value {
    let rcode = rcode_name(response.rcode);
    json!({
        "apiVersion": API_VERSION,
        "command": "dns.query",
        "status": if exit_code == 0 { "ok" } else { "fail" },
        "exit_code": exit_code,
        "summary": {
            "message": format!(
                "{} {} via {}: {} answer(s), {rcode}",
                response.name,
                response.query_type.as_str(),
                response.server,
                response.answers.len()
            ),
            "answers": response.answers.len(),
            "rcode": rcode,
        },
        "query": {
            "name": response.name,
            "type": response.query_type.as_str(),
            "server": response.server,
        },
        "rcode": rcode,
        "rcode_code": response.rcode,
        "authoritative": response.authoritative,
        "truncated": response.truncated,
        "answers": response.answers.iter().map(|answer| json!({
            "name": answer.name,
            "type": answer.record_type,
            "class": answer.class,
            "ttl": answer.ttl,
            "data": answer.data,
        })).collect::<Vec<_>>(),
    })
}

fn emit_failure(format: Format, command: &str, failure: &Failure) {
    match format {
        Format::Human => eprintln!("{}", failure.message),
        Format::Json => println!(
            "{}",
            json!({
                "apiVersion": API_VERSION,
                "command": command,
                "status": "fail",
                "exit_code": failure.code,
                "summary": { "message": failure.message },
            })
        ),
    }
}

fn requested_format(args: &[String]) -> Format {
    args.windows(2)
        .find(|pair| pair[0] == "--format" && pair[1] == "json")
        .map(|_| Format::Json)
        .unwrap_or(Format::Human)
}

fn stable_hash(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0xcbf29ce484222325, |hash, byte| {
        (hash ^ u64::from(*byte)).wrapping_mul(0x100000001b3)
    })
}

fn usage() -> &'static str {
    "usage: vzctl dns status [--format human|json]\n       vzctl dns query <name> [--type A|AAAA|PTR] [--server <IP:port>] [--format human|json]\n       vzctl dns install-resolver [--project <name>] [--config <path>] [--cidr <IPv4/len>]... [--format human|json]\n       vzctl dns uninstall-resolver [--project <name>] [--config <path>] [--format human|json]\n       vzctl dns install-bind-helper [--allow-uid <uid>]|uninstall-bind-helper [--format human|json]"
}

pub(crate) struct DoctorHostListenerCheck {
    pub(crate) id: &'static str,
    pub(crate) ok: bool,
    pub(crate) message: String,
    pub(crate) details: Value,
}

/// Live UDP probe for the host DNS listener (catches stale :15353 sockets).
pub(crate) fn doctor_host_listener_check(port: u16, port_in_use: bool) -> DoctorHostListenerCheck {
    let server = format!("127.0.0.1:{port}");
    let details = json!({
        "server": server,
        "port_in_use": port_in_use,
    });
    if !port_in_use {
        return DoctorHostListenerCheck {
            id: "dns.host_probe",
            ok: true,
            message: format!("host DNS probe skipped; {server} is not in use"),
            details,
        };
    }
    match probe_host_listener(&server) {
        Ok(()) => DoctorHostListenerCheck {
            id: "dns.host_probe",
            ok: true,
            message: format!("host DNS responds on {server}"),
            details,
        },
        Err(error) => DoctorHostListenerCheck {
            id: "dns.host_probe",
            ok: false,
            message: format!("host DNS on {server} does not respond ({error})"),
            details: json!({
                "server": server,
                "port_in_use": port_in_use,
                "error": error,
            }),
        },
    }
}

fn probe_host_listener(server: &str) -> Result<(), String> {
    let address = server
        .parse::<SocketAddr>()
        .map_err(|_| format!("invalid DNS server {server}; expected IP:port"))?;
    let transaction_id = transaction_id();
    let request = build_query(transaction_id, "vz.test", QueryType::A);
    let bind_address = match address.ip() {
        IpAddr::V4(_) => "0.0.0.0:0",
        IpAddr::V6(_) => "[::]:0",
    };
    let socket =
        UdpSocket::bind(bind_address).map_err(|error| format!("create UDP socket: {error}"))?;
    socket
        .set_read_timeout(Some(DNS_TIMEOUT))
        .map_err(|error| format!("set UDP timeout: {error}"))?;
    socket
        .connect(address)
        .map_err(|error| format!("connect UDP socket: {error}"))?;
    socket
        .send(&request)
        .map_err(|error| format!("send UDP query: {error}"))?;
    let mut buffer = [0_u8; 512];
    let count = socket
        .recv(&mut buffer)
        .map_err(|error| format!("receive UDP response: {error}"))?;
    if count >= DNS_HEADER_LENGTH {
        Ok(())
    } else {
        Err("response is shorter than DNS header".into())
    }
}

pub(crate) struct DoctorBindHelperCheck {
    pub(crate) id: &'static str,
    pub(crate) ok: bool,
    pub(crate) message: String,
    pub(crate) details: Value,
}

/// Doctor probe for privileged guest-DNS bind helper (LaunchDaemon + UDS).
pub(crate) fn doctor_bind_helper_check() -> DoctorBindHelperCheck {
    let guest_port = std::env::var("VZCTL_DNS_GUEST_PORT")
        .ok()
        .and_then(|value| value.parse::<u16>().ok())
        .unwrap_or(53);
    let socket_path = std::env::var("VZCTL_DNS_BIND_SOCK")
        .unwrap_or_else(|_| BIND_HELPER_SOCKET_DEFAULT.to_string());
    let binary = Path::new(BIND_HELPER_LIBEXEC);
    let marker = Path::new(BIND_HELPER_MARKER);
    let plist = Path::new(BIND_HELPER_PLIST);
    let binary_present = binary.is_file();
    let marker_present = marker.is_file();
    let plist_present = plist.is_file();
    let managed = marker_present
        && fs::read_to_string(marker)
            .map(|content| {
                content.lines().any(|line| line == MANAGED_MARKER)
                    && content
                        .lines()
                        .any(|line| line.starts_with("# allow-uid: "))
            })
            .unwrap_or(false);
    let socket_present = Path::new(&socket_path).exists();
    let socket_connectable = UnixStream::connect(&socket_path).is_ok();
    let launchd_loaded = launchctl_bind_helper_loaded();

    let outdated = binary_present && bind_helper_outdated();

    let details = json!({
        "guest_port": guest_port,
        "requires_helper": guest_port > 0 && guest_port < 1024,
        "socket": socket_path,
        "socket_present": socket_present,
        "socket_connectable": socket_connectable,
        "binary": BIND_HELPER_LIBEXEC,
        "binary_present": binary_present,
        "binary_outdated": outdated,
        "plist": BIND_HELPER_PLIST,
        "plist_present": plist_present,
        "marker": BIND_HELPER_MARKER,
        "marker_present": marker_present,
        "managed": managed,
        "launchd_loaded": launchd_loaded,
        "label": BIND_HELPER_LABEL,
        "action": "install-bind-helper",
    });

    if guest_port >= 1024 {
        return DoctorBindHelperCheck {
            id: "dns.bind_helper",
            ok: true,
            message: format!(
                "guest DNS uses unprivileged port {guest_port}; bind-helper not required"
            ),
            details,
        };
    }

    if outdated {
        return DoctorBindHelperCheck {
            id: "dns.bind_helper",
            ok: false,
            message: "dns bind-helper is from another vzctl version; run: sudo vzctl dns install-bind-helper"
                .into(),
            details,
        };
    }

    if socket_connectable && binary_present && managed {
        return DoctorBindHelperCheck {
            id: "dns.bind_helper",
            ok: true,
            message: format!("dns bind-helper ready ({socket_path}; guest :{guest_port})"),
            details,
        };
    }

    let mut missing = Vec::new();
    if !binary_present {
        missing.push("binary");
    }
    if !managed {
        missing.push("managed marker");
    }
    if !plist_present {
        missing.push("LaunchDaemon plist");
    }
    if !launchd_loaded {
        missing.push("launchd job");
    }
    if !socket_connectable {
        missing.push("socket");
    }
    DoctorBindHelperCheck {
        id: "dns.bind_helper",
        ok: false,
        message: format!(
            "dns bind-helper missing ({}); run: sudo vzctl dns install-bind-helper",
            missing.join(", ")
        ),
        details,
    }
}

fn launchctl_bind_helper_loaded() -> bool {
    std::process::Command::new("launchctl")
        .args(["print", &format!("system/{BIND_HELPER_LABEL}")])
        .output()
        .map(|output| output.status.success())
        .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::bind_helper::{
        bind_helper_plist_content, bind_helper_source_candidates,
        check_bind_helper_source_permissions, sha256_hex, verify_bind_helper_binary,
    };
    use super::resolver::{resolver_path, reverse_resolver_content};
    use super::wire::{append_u16, parse_response, DnsAnswer};
    use super::*;
    use serde_json::Value;
    use std::io::Write;
    use std::io::{BufRead, BufReader};
    use std::net::Ipv6Addr;
    use std::os::unix::fs::symlink;
    use std::os::unix::fs::PermissionsExt;
    use std::thread;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(name: &str) -> PathBuf {
        static NEXT_FIXTURE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let fixture = NEXT_FIXTURE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = PathBuf::from("/private/tmp").join(format!(
            "vzctl-dns-{name}-{fixture}-{}-{unique}",
            std::process::id()
        ));
        fs::create_dir(&path).unwrap();
        path
    }

    fn scope(owner: &str) -> Scope {
        Scope {
            project: "edge-dmz".to_string(),
            owner: owner.to_string(),
        }
    }

    #[test]
    fn bind_helper_source_candidates_are_absolute_and_not_cwd_or_home() {
        for path in bind_helper_source_candidates() {
            assert!(path.is_absolute(), "{}", path.display());
            assert!(!path.starts_with("daemon"));
            if let Some(home) = std::env::var_os("HOME") {
                assert!(
                    !path.starts_with(PathBuf::from(home).join(".local/bin"))
                        || path.parent()
                            == std::env::current_exe()
                                .ok()
                                .and_then(|exe| fs::canonicalize(exe).ok())
                                .as_deref()
                                .and_then(Path::parent)
                );
            }
        }
    }

    #[test]
    fn bind_helper_source_rejects_writable_or_foreign_files() {
        let dir = temp_dir("bind-src");
        let file = dir.join("vz-dns-bind");
        fs::write(&file, b"x").unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
        // SAFETY: getuid takes no arguments, cannot fail and touches no memory.
        let uid = unsafe { libc::getuid() };
        fs::set_permissions(&file, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(check_bind_helper_source_permissions(&file, uid).is_ok());
        fs::set_permissions(&file, fs::Permissions::from_mode(0o775)).unwrap();
        assert!(check_bind_helper_source_permissions(&file, uid).is_err());
        fs::set_permissions(&file, fs::Permissions::from_mode(0o755)).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o777)).unwrap();
        assert!(check_bind_helper_source_permissions(&file, uid).is_err());
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
        if uid != 0 {
            // Owned by the current user but allowed uid is someone else.
            assert!(check_bind_helper_source_permissions(&file, uid + 1).is_err());
        }
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn bind_helper_verification_requires_macho_signature_and_identifier() {
        let dir = temp_dir("bind-verify");
        let script = dir.join("script");
        fs::write(&script, b"#!/bin/sh\nid\n").unwrap();
        let bytes = fs::read(&script).unwrap();
        assert!(verify_bind_helper_binary(&script, &bytes, None)
            .unwrap_err()
            .message
            .contains("Mach-O"));
        // A validly signed Apple binary has the wrong identifier.
        let ls = dir.join("ls");
        fs::copy("/bin/ls", &ls).unwrap();
        let bytes = fs::read(&ls).unwrap();
        assert!(verify_bind_helper_binary(&ls, &bytes, Some("00"))
            .unwrap_err()
            .message
            .contains("SHA-256 mismatch"));
        let error = verify_bind_helper_binary(&ls, &bytes, None).unwrap_err();
        assert!(error.message.contains("identifier"), "{}", error.message);
        // An ad-hoc signed copy named vz-dns-bind passes and reports its hash.
        let helper = dir.join("vz-dns-bind");
        fs::copy("/bin/ls", &helper).unwrap();
        let signed = std::process::Command::new("/usr/bin/codesign")
            .args(["--force", "--sign", "-", "--identifier", "vz-dns-bind"])
            .arg(&helper)
            .output()
            .unwrap();
        if signed.status.success() {
            let bytes = fs::read(&helper).unwrap();
            let digest = verify_bind_helper_binary(&helper, &bytes, None).unwrap();
            assert_eq!(digest, sha256_hex(&bytes));
            assert!(
                verify_bind_helper_binary(&helper, &bytes, Some(&digest.to_uppercase())).is_ok()
            );
        }
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn doctor_host_listener_probe_skips_when_port_is_free() {
        let check = doctor_host_listener_check(15353, false);
        assert!(check.ok);
        assert_eq!(check.id, "dns.host_probe");
        assert!(check.message.contains("skipped"));
    }

    fn zones(cidrs: &[&str]) -> BTreeSet<String> {
        cidrs
            .iter()
            .flat_map(|cidr| reverse_zones_for_cidr(cidr).unwrap())
            .collect()
    }

    #[test]
    fn reverse_zones_are_octet_aligned_per_cidr() {
        assert_eq!(
            reverse_zones_for_cidr("10.0.80.0/24").unwrap(),
            vec!["80.0.10.in-addr.arpa"]
        );
        assert_eq!(
            reverse_zones_for_cidr("10.80.0.0/16").unwrap(),
            vec!["80.10.in-addr.arpa"]
        );
        assert_eq!(
            reverse_zones_for_cidr("10.0.80.0/23").unwrap(),
            vec!["80.0.10.in-addr.arpa", "81.0.10.in-addr.arpa"]
        );
        // Longer-than-/24 prefixes claim the enclosing /24 zone.
        assert_eq!(
            reverse_zones_for_cidr("192.168.64.0/30").unwrap(),
            vec!["64.168.192.in-addr.arpa"]
        );
        assert_eq!(
            reverse_zones_for_cidr("10.0.80.1/24").unwrap_err().code,
            EXIT_INVALID_INPUT
        );
        assert_eq!(
            reverse_zones_for_cidr("nope").unwrap_err().code,
            EXIT_INVALID_INPUT
        );
    }

    #[test]
    fn install_and_uninstall_are_idempotent() {
        let dir = temp_dir("idempotent");
        let scope = scope("config-a");
        let reverse_zones = zones(&["10.0.80.0/24"]);
        let (path, first) = install(&dir, &scope, 15353, &reverse_zones).unwrap();
        assert_eq!(first, Change::Installed);
        let reverse = dir.join("80.0.10.in-addr.arpa");
        assert!(fs::read_to_string(&reverse)
            .unwrap()
            .contains(REVERSE_SCOPE_MARKER));
        assert_eq!(
            install(&dir, &scope, 15353, &reverse_zones).unwrap().1,
            Change::Unchanged
        );
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o644
        );
        assert_eq!(uninstall(&dir, &scope).unwrap().1, Change::Removed);
        assert!(!reverse.exists());
        assert_eq!(uninstall(&dir, &scope).unwrap().1, Change::Absent);
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn shared_reverse_resolver_survives_until_last_project_is_removed() {
        let dir = temp_dir("shared-reverse");
        let first = scope("config-a");
        let second = Scope {
            project: "payments".to_string(),
            owner: "config-b".to_string(),
        };
        install(&dir, &first, 15353, &zones(&["10.0.80.0/24"])).unwrap();
        install(&dir, &second, 15353, &zones(&["10.0.90.0/24"])).unwrap();
        let first_reverse = dir.join("80.0.10.in-addr.arpa");
        let second_reverse = dir.join("90.0.10.in-addr.arpa");

        uninstall(&dir, &first).unwrap();
        assert!(first_reverse.exists());
        assert!(second_reverse.exists());
        uninstall(&dir, &second).unwrap();
        assert!(!first_reverse.exists());
        assert!(!second_reverse.exists());
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn install_migrates_legacy_catch_all_reverse_resolver() {
        let dir = temp_dir("legacy-reverse");
        let legacy = dir.join(LEGACY_REVERSE_RESOLVER_DOMAIN);
        fs::write(&legacy, reverse_resolver_content(15353)).unwrap();

        install(&dir, &scope("config-a"), 15353, &zones(&["10.0.80.0/24"])).unwrap();

        assert!(!legacy.exists());
        assert!(dir.join("80.0.10.in-addr.arpa").exists());
        // Without CIDR knowledge the legacy file stays (no scoped replacement).
        fs::write(&legacy, reverse_resolver_content(15353)).unwrap();
        install(&dir, &scope("config-a"), 15353, &BTreeSet::new()).unwrap();
        assert!(legacy.exists());
        // Last-project uninstall removes it together with the scoped zones.
        uninstall(&dir, &scope("config-a")).unwrap();
        assert!(!legacy.exists());
        assert!(!dir.join("80.0.10.in-addr.arpa").exists());
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn foreign_reverse_resolver_is_never_overwritten() {
        let dir = temp_dir("reverse-collision");
        let reverse = dir.join("80.0.10.in-addr.arpa");
        fs::write(&reverse, "nameserver 192.0.2.53\n").unwrap();

        assert_eq!(
            install(&dir, &scope("config-a"), 15353, &zones(&["10.0.80.0/24"]))
                .unwrap_err()
                .code,
            EXIT_RESOLVER
        );
        assert_eq!(
            fs::read_to_string(&reverse).unwrap(),
            "nameserver 192.0.2.53\n"
        );
        assert!(!resolver_path(&dir, "edge-dmz").exists());
        // Uninstall leaves foreign reverse files untouched as well.
        install(&dir, &scope("config-a"), 15353, &BTreeSet::new()).unwrap();
        uninstall(&dir, &scope("config-a")).unwrap();
        assert!(reverse.exists());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn install_updates_port_for_same_owner() {
        let dir = temp_dir("update");
        let scope = scope("config-a");
        let reverse_zones = zones(&["10.0.80.0/24"]);
        let (path, _) = install(&dir, &scope, 15353, &reverse_zones).unwrap();
        assert_eq!(
            install(&dir, &scope, 15354, &reverse_zones).unwrap().1,
            Change::Updated
        );
        assert!(fs::read_to_string(path).unwrap().contains("port 15354"));
        assert!(fs::read_to_string(dir.join("80.0.10.in-addr.arpa"))
            .unwrap()
            .contains("port 15354"));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn collision_is_never_overwritten_or_removed() {
        let dir = temp_dir("collision");
        let first = scope("config-a");
        let second = scope("config-b");
        let (path, _) = install(&dir, &first, 15353, &BTreeSet::new()).unwrap();
        let original = fs::read_to_string(&path).unwrap();
        assert_eq!(
            install(&dir, &second, 15353, &BTreeSet::new())
                .unwrap_err()
                .code,
            EXIT_RESOLVER
        );
        assert_eq!(uninstall(&dir, &second).unwrap_err().code, EXIT_RESOLVER);
        assert_eq!(fs::read_to_string(&path).unwrap(), original);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn symlink_target_is_rejected() {
        let dir = temp_dir("symlink");
        let target = dir.join("foreign");
        fs::write(&target, "keep\n").unwrap();
        let path = resolver_path(&dir, "edge-dmz");
        symlink(&target, &path).unwrap();
        assert_eq!(
            install(&dir, &scope("config-a"), 15353, &BTreeSet::new())
                .unwrap_err()
                .code,
            EXIT_RESOLVER
        );
        assert_eq!(fs::read_to_string(target).unwrap(), "keep\n");
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn scope_accepts_environment_directory() {
        let dir = temp_dir("config-dir");
        let config = dir.join(DEFAULT_CONFIG);
        fs::write(
            &config,
            "apiVersion: hypernetwork/v1\nspec:\n  project: edge-dmz\n",
        )
        .unwrap();
        let options = Options {
            action: Action::Install,
            project: None,
            config: dir.clone(),
            config_explicit: true,
            format: Format::Human,
            query_name: None,
            query_type: QueryType::A,
            server: DEFAULT_DNS_SERVER.to_string(),
            allow_uid: None,
            cidrs: Vec::new(),
        };
        let resolved = resolve_scope(&options).unwrap();
        assert_eq!(resolved.project, "edge-dmz");
        assert!(resolved.owner.starts_with("config-"));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn scope_uses_spec_project_and_config_identity() {
        let dir = temp_dir("config");
        let config = dir.join(DEFAULT_CONFIG);
        fs::write(
            &config,
            "apiVersion: hypernetwork/v1\nspec:\n  project: edge-dmz\n",
        )
        .unwrap();
        let options = Options {
            action: Action::Install,
            project: None,
            config: config.clone(),
            config_explicit: false,
            format: Format::Human,
            query_name: None,
            query_type: QueryType::A,
            server: DEFAULT_DNS_SERVER.to_string(),
            allow_uid: None,
            cidrs: Vec::new(),
        };
        let resolved = resolve_scope(&options).unwrap();
        assert_eq!(resolved.project, "edge-dmz");
        assert!(resolved.owner.starts_with("config-"));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn rejects_noncanonical_project_labels() {
        assert!(validate_project("edge-dmz").is_ok());
        for project in ["Edge", "../edge", "edge.dmz", "-edge", "edge-", ""] {
            assert_eq!(
                validate_project(project).unwrap_err().code,
                EXIT_INVALID_INPUT
            );
        }
    }

    #[test]
    fn json_success_uses_cli_v1_command_name() {
        let value: Value = json!({
            "apiVersion": API_VERSION,
            "command": Action::Install.command(),
            "status": "ok",
            "exit_code": 0
        });
        assert_eq!(value["command"], "dns.install-resolver");
        assert_eq!(value["apiVersion"], API_VERSION);
        assert_eq!(
            Action::InstallBindHelper.command(),
            "dns.install-bind-helper"
        );
        assert_eq!(
            Action::UninstallBindHelper.command(),
            "dns.uninstall-bind-helper"
        );
    }

    #[test]
    fn bind_helper_plist_substitutes_placeholders() {
        let plist = bind_helper_plist_content(501).unwrap();
        assert!(plist.contains(BIND_HELPER_LIBEXEC));
        assert!(plist.contains("<string>501</string>"));
        assert!(plist.contains(BIND_HELPER_SOCKET));
        assert!(plist.contains(BIND_HELPER_LABEL));
        assert!(!plist.contains("__BINARY_PATH__"));
        assert!(!plist.contains("__ALLOW_UID__"));
    }

    #[test]
    fn bind_helper_parse_rejects_project_flags() {
        let err = parse(
            ["install-bind-helper", "--project", "edge-dmz"]
                .into_iter()
                .map(str::to_string),
        )
        .unwrap_err();
        assert_eq!(err.code, EXIT_USAGE);
        let ok = parse(
            ["install-bind-helper", "--format", "json"]
                .into_iter()
                .map(str::to_string),
        )
        .unwrap();
        assert_eq!(ok.action, Action::InstallBindHelper);
        assert_eq!(ok.format, Format::Json);
    }

    #[test]
    fn doctor_bind_helper_check_reports_missing_without_socket() {
        // Unprivileged guest-port override → ok without LaunchDaemon.
        let _env = crate::test_env::lock();
        std::env::set_var("VZCTL_DNS_GUEST_PORT", "15353");
        let check = doctor_bind_helper_check();
        std::env::remove_var("VZCTL_DNS_GUEST_PORT");
        assert!(check.ok, "{}", check.message);
        assert_eq!(check.id, "dns.bind_helper");
        assert_eq!(check.details["requires_helper"], false);

        std::env::set_var("VZCTL_DNS_GUEST_PORT", "53");
        std::env::set_var(
            "VZCTL_DNS_BIND_SOCK",
            format!(
                "/tmp/vzctl-dns-bind-missing-{}-{}.sock",
                std::process::id(),
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            ),
        );
        let check = doctor_bind_helper_check();
        std::env::remove_var("VZCTL_DNS_GUEST_PORT");
        std::env::remove_var("VZCTL_DNS_BIND_SOCK");
        assert!(!check.ok, "{}", check.message);
        assert!(check.message.contains("install-bind-helper"));
        assert_eq!(check.details["action"], "install-bind-helper");
        assert_eq!(check.details["requires_helper"], true);
    }

    #[test]
    fn query_options_accept_name_flags_in_any_order() {
        let options = parse(
            [
                "query",
                "--format",
                "json",
                "--type",
                "aaaa",
                "--server",
                "[::1]:15353",
                "web.dmz.edge-dmz.vz.test.",
            ]
            .into_iter()
            .map(str::to_string),
        )
        .unwrap();
        assert_eq!(options.action, Action::Query);
        assert_eq!(
            options.query_name.as_deref(),
            Some("web.dmz.edge-dmz.vz.test.")
        );
        assert_eq!(options.query_type, QueryType::Aaaa);
        assert_eq!(options.server, "[::1]:15353");
        assert_eq!(options.format, Format::Json);

        let reverse = parse(
            ["query", "10.0.80.10.in-addr.arpa", "--type", "PTR"]
                .into_iter()
                .map(str::to_string),
        )
        .unwrap();
        assert_eq!(reverse.query_type, QueryType::Ptr);
    }

    #[test]
    fn status_options_and_rpc() {
        let options = parse(
            ["status", "--format", "json"]
                .into_iter()
                .map(str::to_string),
        )
        .unwrap();
        assert_eq!(options.action, Action::Status);
        assert_eq!(options.format, Format::Json);

        let dir = temp_dir("status-rpc");
        let socket = dir.join("vz.sock");
        let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = String::new();
            BufReader::new(stream.try_clone().unwrap())
                .read_line(&mut request)
                .unwrap();
            assert!(request.contains("dns.status"), "{request}");
            writeln!(
                stream,
                r#"{{"jsonrpc":"2.0","result":{{"ok":true,"listeners":["127.0.0.1:15353"],"records":2,"zones":1,"ttl":15,"upstream":"system","last_error":null}},"id":1}}"#
            )
            .unwrap();
        });
        let dns = dns_status(&socket).unwrap();
        server.join().unwrap();
        fs::remove_dir_all(dir).unwrap();
        assert_eq!(dns["ok"], true);
        assert_eq!(dns["records"], 2);
    }

    #[test]
    fn query_rejects_missing_name_and_unsupported_type() {
        let missing = parse(["query"].into_iter().map(str::to_string)).unwrap_err();
        assert_eq!(missing.code, EXIT_USAGE);
        let unsupported = parse(
            ["query", "web.vz.test", "--type", "MX"]
                .into_iter()
                .map(str::to_string),
        )
        .unwrap_err();
        assert_eq!(unsupported.code, EXIT_INVALID_INPUT);
    }

    #[test]
    fn direct_udp_query_decodes_authoritative_a_answer() {
        let (server, handle) = dns_fixture(0, Some([10, 80, 0, 10]));
        let response = execute_query("web.dmz.edge-dmz.vz.test", QueryType::A, &server).unwrap();
        handle.join().unwrap();

        assert_eq!(response.rcode, 0);
        assert!(response.authoritative);
        assert!(!response.truncated);
        assert_eq!(
            response.answers,
            vec![DnsAnswer {
                name: "web.dmz.edge-dmz.vz.test".to_string(),
                record_type: "A".to_string(),
                class: "IN".to_string(),
                ttl: 15,
                data: "10.80.0.10".to_string(),
            }]
        );
    }

    #[test]
    fn nxdomain_keeps_rcode_and_answers_in_failure_envelope() {
        let (server, handle) = dns_fixture(3, None);
        let response =
            execute_query("missing.dmz.edge-dmz.vz.test", QueryType::A, &server).unwrap();
        handle.join().unwrap();
        let value = query_json(&response, EXIT_DNS_QUERY);

        assert_eq!(value["status"], "fail");
        assert_eq!(value["exit_code"], EXIT_DNS_QUERY);
        assert_eq!(value["rcode"], "NXDOMAIN");
        assert_eq!(value["rcode_code"], 3);
        assert_eq!(value["answers"], json!([]));
    }

    #[test]
    fn response_parser_decodes_aaaa_answer() {
        let transaction_id = 0x1234;
        let request = build_query(transaction_id, "db.dmz.edge-dmz.vz.test", QueryType::Aaaa);
        let mut response = Vec::new();
        append_u16(&mut response, transaction_id);
        append_u16(&mut response, 0x8480);
        append_u16(&mut response, 1);
        append_u16(&mut response, 1);
        append_u16(&mut response, 0);
        append_u16(&mut response, 0);
        response.extend_from_slice(&request[DNS_HEADER_LENGTH..]);
        append_u16(&mut response, 0xc00c);
        append_u16(&mut response, 28);
        append_u16(&mut response, 1);
        response.extend_from_slice(&15_u32.to_be_bytes());
        append_u16(&mut response, 16);
        response.extend_from_slice(&Ipv6Addr::LOCALHOST.octets());

        let parsed = parse_response(
            &response,
            transaction_id,
            "db.dmz.edge-dmz.vz.test",
            QueryType::Aaaa,
            DEFAULT_DNS_SERVER,
        )
        .unwrap();
        assert_eq!(parsed.answers[0].record_type, "AAAA");
        assert_eq!(parsed.answers[0].data, "::1");
    }

    #[test]
    fn response_parser_decodes_ptr_answer() {
        let transaction_id = 0x5678;
        let query_name = "10.0.80.10.in-addr.arpa";
        let target = "web.dmz.edge-dmz.vz.test";
        let request = build_query(transaction_id, query_name, QueryType::Ptr);
        let mut response = Vec::new();
        append_u16(&mut response, transaction_id);
        append_u16(&mut response, 0x8480);
        append_u16(&mut response, 1);
        append_u16(&mut response, 1);
        append_u16(&mut response, 0);
        append_u16(&mut response, 0);
        response.extend_from_slice(&request[DNS_HEADER_LENGTH..]);
        append_u16(&mut response, 0xc00c);
        append_u16(&mut response, 12);
        append_u16(&mut response, 1);
        response.extend_from_slice(&15_u32.to_be_bytes());
        let mut encoded_target = Vec::new();
        for label in target.split('.') {
            encoded_target.push(label.len() as u8);
            encoded_target.extend_from_slice(label.as_bytes());
        }
        encoded_target.push(0);
        append_u16(&mut response, encoded_target.len() as u16);
        response.extend_from_slice(&encoded_target);

        let parsed = parse_response(
            &response,
            transaction_id,
            query_name,
            QueryType::Ptr,
            DEFAULT_DNS_SERVER,
        )
        .unwrap();
        assert_eq!(parsed.answers[0].record_type, "PTR");
        assert_eq!(parsed.answers[0].data, target);
    }

    #[test]
    fn transport_failure_envelope_keeps_query_shape() {
        let options = parse(
            ["query", "web.dmz.edge-dmz.vz.test", "--format", "json"]
                .into_iter()
                .map(str::to_string),
        )
        .unwrap();
        let value = query_failure_json(
            &options,
            &Failure::new(EXIT_DNS_QUERY, "receive UDP response: timed out"),
        );
        assert_eq!(value["command"], "dns.query");
        assert_eq!(value["exit_code"], EXIT_DNS_QUERY);
        assert!(value["rcode"].is_null());
        assert_eq!(value["answers"], json!([]));
        assert_eq!(value["query"]["server"], DEFAULT_DNS_SERVER);
    }

    #[test]
    fn query_json_matches_cli_v1_golden_shape() {
        let response = QueryResponse {
            name: "web.dmz.edge-dmz.vz.test".to_string(),
            query_type: QueryType::A,
            server: DEFAULT_DNS_SERVER.to_string(),
            rcode: 0,
            authoritative: true,
            truncated: false,
            answers: vec![DnsAnswer {
                name: "web.dmz.edge-dmz.vz.test".to_string(),
                record_type: "A".to_string(),
                class: "IN".to_string(),
                ttl: 15,
                data: "10.80.0.10".to_string(),
            }],
        };
        let expected: Value =
            serde_json::from_str(include_str!("../tests/golden/dns-query.json")).unwrap();
        assert_eq!(query_json(&response, 0), expected);
    }

    fn dns_fixture(rcode: u16, address: Option<[u8; 4]>) -> (String, thread::JoinHandle<()>) {
        let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
        let endpoint = socket.local_addr().unwrap().to_string();
        let handle = thread::spawn(move || {
            let mut request = [0_u8; 512];
            let (count, peer) = socket.recv_from(&mut request).unwrap();
            let mut response = Vec::new();
            response.extend_from_slice(&request[..2]);
            append_u16(&mut response, 0x8480 | rcode);
            append_u16(&mut response, 1);
            append_u16(&mut response, u16::from(address.is_some()));
            append_u16(&mut response, 0);
            append_u16(&mut response, 0);
            response.extend_from_slice(&request[DNS_HEADER_LENGTH..count]);
            if let Some(address) = address {
                append_u16(&mut response, 0xc00c);
                append_u16(&mut response, 1);
                append_u16(&mut response, 1);
                response.extend_from_slice(&15_u32.to_be_bytes());
                append_u16(&mut response, 4);
                response.extend_from_slice(&address);
            }
            socket.send_to(&response, peer).unwrap();
        });
        (endpoint, handle)
    }
}
