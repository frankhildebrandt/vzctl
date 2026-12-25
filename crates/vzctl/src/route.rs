use crate::exit::{EXIT_INVALID_INPUT, EXIT_ROUTE, EXIT_SUPERVISOR, EXIT_USAGE};
use crate::failure::Failure;
use crate::supervisor_rpc::{self, ExitPolicy, Timeouts};
use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

const API_VERSION: &str = "vzctl.dev/v1";
const DEFAULT_CONFIG: &str = "hypernetwork.config.yaml";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Format {
    Human,
    Json,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Action {
    Apply,
    Plan,
    Status,
}

impl Action {
    fn command(self) -> &'static str {
        match self {
            Self::Apply => "route.apply",
            Self::Plan => "route.plan",
            Self::Status => "route.status",
        }
    }
}

#[derive(Debug, Eq, PartialEq)]
struct Options {
    action: Action,
    router: Option<String>,
    config: Option<PathBuf>,
    format: Format,
}

pub(crate) fn command(args: impl Iterator<Item = String>, socket_path: &Path) -> ExitCode {
    let args = args.collect::<Vec<_>>();
    let requested_format = requested_format(&args);
    let command = match args.first().map(String::as_str) {
        Some("plan") => "route.plan",
        Some("apply") => "route.apply",
        Some("status") => "route.status",
        _ => "route",
    };
    let options = match parse(args.into_iter()) {
        Ok(options) => options,
        Err(failure) => {
            emit_failure(requested_format, command, &failure);
            return ExitCode::from(failure.code);
        }
    };
    let params = match request_params(&options) {
        Ok(params) => params,
        Err(failure) => {
            emit_failure(options.format, options.action.command(), &failure);
            return ExitCode::from(failure.code);
        }
    };
    match rpc(socket_path, options.action.command(), params) {
        Ok(result) => {
            let routers = result["routers"].as_array().cloned().unwrap_or_default();
            let changed = result["changed"].as_bool().unwrap_or(false);
            let rule_count = routers
                .iter()
                .map(|router| router["rules"].as_array().map(Vec::len).unwrap_or(0))
                .sum::<usize>();
            let mut envelope =
                success_envelope(options.action.command(), routers, changed, rule_count);
            add_members(&mut envelope, &result["members"]);
            match options.format {
                Format::Json => println!("{envelope}"),
                Format::Human => print_human(&envelope),
            }
            ExitCode::SUCCESS
        }
        Err(failure) => {
            let failure = if options.action == Action::Status
                && failure.message.contains("no active vzctl nftables")
            {
                Failure::new(
                    failure.code,
                    format!(
                        "{}; empty nftables can also mean policy-drop with no extra allows — check route plan --format json",
                        failure.message
                    ),
                )
            } else {
                failure
            };
            emit_failure(options.format, options.action.command(), &failure);
            ExitCode::from(failure.code)
        }
    }
}

fn parse(mut args: impl Iterator<Item = String>) -> Result<Options, Failure> {
    let action = match args.next().as_deref() {
        Some("apply") => Action::Apply,
        Some("plan") => Action::Plan,
        Some("status") => Action::Status,
        _ => return Err(Failure::new(EXIT_USAGE, usage())),
    };
    let mut router = None;
    let mut config = None;
    let mut format = Format::Human;
    while let Some(argument) = args.next() {
        match argument.as_str() {
            "--router" => {
                let value = args
                    .next()
                    .filter(|value| !value.is_empty())
                    .ok_or_else(|| Failure::new(EXIT_USAGE, "--router requires a VM id"))?;
                if router.replace(value).is_some() {
                    return Err(Failure::new(EXIT_USAGE, "--router may only be used once"));
                }
            }
            "--config" if action != Action::Status => {
                let value = args
                    .next()
                    .filter(|value| !value.is_empty())
                    .ok_or_else(|| Failure::new(EXIT_USAGE, "--config requires a path"))?;
                if config.replace(PathBuf::from(value)).is_some() {
                    return Err(Failure::new(EXIT_USAGE, "--config may only be used once"));
                }
            }
            "--format" => {
                format = match args.next().as_deref() {
                    Some("human") => Format::Human,
                    Some("json") => Format::Json,
                    Some(value) => {
                        return Err(Failure::new(
                            EXIT_USAGE,
                            format!("unsupported route format: {value}"),
                        ))
                    }
                    None => {
                        return Err(Failure::new(EXIT_USAGE, "--format requires human or json"))
                    }
                }
            }
            "-h" | "--help" => return Err(Failure::new(EXIT_USAGE, usage())),
            _ => {
                return Err(Failure::new(
                    EXIT_USAGE,
                    format!("unknown route option: {argument}"),
                ))
            }
        }
    }
    Ok(Options {
        action,
        router,
        config,
        format,
    })
}

fn request_params(options: &Options) -> Result<Value, Failure> {
    if options.action == Action::Status {
        return Ok(json!({"router":options.router,"policies":[]}));
    }
    let explicit = options.config.as_deref();
    let default = Path::new(DEFAULT_CONFIG);
    let path = explicit.or_else(|| default.is_file().then_some(default));
    let Some(path) = path else {
        if options.router.is_none() {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                "route plan/apply requires a config with spec.project or explicit --router",
            ));
        }
        return Ok(json!({"router":options.router,"policies":[]}));
    };
    let source = fs::read_to_string(path).map_err(|error| {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("read policy config {}: {error}", path.display()),
        )
    })?;
    let root: Value = serde_yaml::from_str(&source).map_err(|error| {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("parse policy config {}: {error}", path.display()),
        )
    })?;
    let project = match root.pointer("/spec/project") {
        None => None,
        Some(Value::String(project))
            if project
                .as_bytes()
                .first()
                .is_some_and(u8::is_ascii_alphanumeric)
                && project
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || b"._-".contains(&byte)) =>
        {
            Some(project.as_str())
        }
        Some(_) => {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                "invalid spec.project in route config",
            ))
        }
    };
    if project.is_none() && options.router.is_none() {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            "route config without spec.project requires explicit --router",
        ));
    }
    let router = match (project, options.router.as_deref()) {
        (Some(project), Some(router)) if !router.contains('/') => {
            Some(format!("{project}/{router}"))
        }
        (Some(project), Some(router)) if !router.starts_with(&format!("{project}/")) => {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                format!("router {router} is outside project {project}"),
            ))
        }
        (_, router) => router.map(str::to_owned),
    };
    let policies = root
        .pointer("/spec/policies")
        .or_else(|| root.get("policies"))
        .cloned()
        .unwrap_or_else(|| json!([]));
    validate_policies(&policies)?;
    let mut params = json!({"project":project,"router":router,"policies":policies});
    if project.is_some() {
        params["routes"] = member_routes(&root)?;
    }
    Ok(params)
}

/// `spec.routes` of a stack config; the supervisor plans member routes from it.
fn member_routes(root: &Value) -> Result<Value, Failure> {
    let routes = root
        .pointer("/spec/routes")
        .cloned()
        .unwrap_or_else(|| json!([]));
    if !routes.is_array() {
        return Err(Failure::new(EXIT_INVALID_INPUT, "routes must be an array"));
    }
    Ok(routes)
}

fn validate_policies(policies: &Value) -> Result<(), Failure> {
    let policies = policies
        .as_array()
        .ok_or_else(|| Failure::new(EXIT_INVALID_INPUT, "policies must be an array"))?;
    let mut names = std::collections::BTreeSet::new();
    for policy in policies {
        let policy = policy
            .as_object()
            .ok_or_else(|| Failure::new(EXIT_INVALID_INPUT, "each policy must be an object"))?;
        let name = required_string(policy, "name")?;
        if !name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b".-_".contains(&byte))
        {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                "policy name may only contain letters, digits, dot, dash, and underscore",
            ));
        }
        if !names.insert(name) {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                "policy names must be unique",
            ));
        }
        required_string(policy, "network")?;
        if required_string(policy, "forward")? != "deny-all" {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                format!("policy {name} forward must be deny-all"),
            ));
        }
        let allows = policy
            .get("allow")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        for allow in allows {
            let allow = allow.as_object().ok_or_else(|| {
                Failure::new(
                    EXIT_INVALID_INPUT,
                    format!("invalid allow rule in policy {name}"),
                )
            })?;
            required_string(allow, "to")?;
            let proto = required_string(allow, "proto")?;
            if !["tcp", "udp", "icmp"].contains(&proto) {
                return Err(Failure::new(
                    EXIT_INVALID_INPUT,
                    format!("policy {name} proto must be tcp, udp, or icmp"),
                ));
            }
            let ports = allow
                .get("ports")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            if proto == "icmp" && !ports.is_empty() {
                return Err(Failure::new(
                    EXIT_INVALID_INPUT,
                    format!("policy {name} ICMP allow must not declare ports"),
                ));
            }
            if proto != "icmp" && ports.is_empty() {
                return Err(Failure::new(
                    EXIT_INVALID_INPUT,
                    format!("policy {name} TCP/UDP allow requires ports"),
                ));
            }
            for port in ports {
                if !matches!(port.as_u64(), Some(1..=65_535)) {
                    return Err(Failure::new(
                        EXIT_INVALID_INPUT,
                        format!("policy {name} port must be 1...65535"),
                    ));
                }
            }
        }
    }
    Ok(())
}

fn required_string<'a>(
    object: &'a serde_json::Map<String, Value>,
    key: &str,
) -> Result<&'a str, Failure> {
    object
        .get(key)
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| Failure::new(EXIT_INVALID_INPUT, format!("policy {key} must be a string")))
}

fn requested_format(args: &[String]) -> Format {
    args.windows(2)
        .find(|pair| pair[0] == "--format" && pair[1] == "json")
        .map(|_| Format::Json)
        .unwrap_or(Format::Human)
}

const ROUTE_RPC: ExitPolicy =
    ExitPolicy::domain(EXIT_SUPERVISOR, EXIT_ROUTE, "route operation failed");

fn rpc(socket_path: &Path, method: &str, params: Value) -> Result<Value, Failure> {
    supervisor_rpc::call(socket_path, method, params, Timeouts::secs(35))
        .map_err(|error| error.into_failure(&ROUTE_RPC))
}

fn print_human(envelope: &Value) {
    println!(
        "{} (changed: {})",
        envelope["summary"]["message"]
            .as_str()
            .unwrap_or("route operation complete"),
        envelope["summary"]["changed"].as_bool().unwrap_or(false)
    );
    for router in envelope["routers"].as_array().into_iter().flatten() {
        println!(
            "  {}: default {}, {} allow rule(s), {}{}",
            router["vm_id"].as_str().unwrap_or("?"),
            router["forward_policy"].as_str().unwrap_or("drop"),
            router["rules"].as_array().map(Vec::len).unwrap_or(0),
            if router["changed"].as_bool().unwrap_or(false) {
                "changed"
            } else {
                "unchanged"
            },
            if router["rules"].as_array().map(Vec::len).unwrap_or(0) == 0 {
                " (no extra allows; policy-drop may still be active)"
            } else {
                ""
            }
        );
        for change in router["policy_changes"].as_array().into_iter().flatten() {
            println!(
                "    {} policy {}",
                change["operation"].as_str().unwrap_or("?"),
                change["policy"].as_str().unwrap_or("?")
            );
        }
    }
    for member in envelope["members"].as_array().into_iter().flatten() {
        let routes = member["routes"]
            .as_array()
            .into_iter()
            .flatten()
            .map(|route| {
                format!(
                    "{} via {}",
                    route["destination"].as_str().unwrap_or("?"),
                    route["via"].as_str().unwrap_or("?")
                )
            })
            .collect::<Vec<_>>();
        println!(
            "  {}: {}{}",
            member["vm_id"].as_str().unwrap_or("?"),
            if routes.is_empty() {
                "no member routes".to_string()
            } else {
                routes.join(", ")
            },
            match member["changed"].as_bool() {
                Some(true) => ", changed",
                Some(false) => ", unchanged",
                None => "",
            }
        );
    }
}

fn success_envelope(command: &str, routers: Vec<Value>, changed: bool, rule_count: usize) -> Value {
    json!({
        "apiVersion": API_VERSION,
        "command": command,
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": format!(
                "{} router configuration(s), {} active allow rule(s)",
                routers.len(),
                rule_count
            ),
            "changed": changed,
        },
        "routers": routers,
    })
}

/// Adds the supervisor's per-VM member routes; omitted when there are none
/// (e.g. `route status`), keeping the router-only envelope unchanged.
fn add_members(envelope: &mut Value, members: &Value) {
    let Some(members) = members.as_array().filter(|members| !members.is_empty()) else {
        return;
    };
    let routes = members
        .iter()
        .map(|member| member["routes"].as_array().map(Vec::len).unwrap_or(0))
        .sum::<usize>();
    envelope["members"] = Value::Array(members.clone());
    if let Some(message) = envelope["summary"]["message"].as_str() {
        envelope["summary"]["message"] = json!(format!(
            "{message}, {routes} member route(s) on {} VM(s)",
            members.len()
        ));
    }
}

fn emit_failure(format: Format, command: &str, failure: &Failure) {
    let _ = crate::emit_command_failure(
        format == Format::Json,
        command,
        failure.code,
        &failure.message,
    );
}

fn usage() -> &'static str {
    "usage: vzctl route apply|plan [--config <path>] [--router <vm-id>] [--format human|json]\n       vzctl route status [--router <vm-id>] [--format human|json]\nplan/apply requires spec.project in config or explicit --router; status may read all projects"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_project_scopes_route_requests_and_rejects_foreign_explicit_router() {
        let path = std::env::temp_dir().join(format!("vz-route-scope-{}.yaml", std::process::id()));
        fs::write(&path, "spec:\n  project: lab.dev\n  policies: []\n").unwrap();
        let mut options = Options {
            action: Action::Plan,
            router: None,
            config: Some(path.clone()),
            format: Format::Json,
        };
        assert_eq!(request_params(&options).unwrap()["project"], "lab.dev");
        options.router = Some("ops".into());
        assert_eq!(request_params(&options).unwrap()["router"], "lab.dev/ops");
        options.router = Some("lab.dev/ops".into());
        assert_eq!(request_params(&options).unwrap()["router"], "lab.dev/ops");
        options.router = Some("lab.dev-other/ops".into());
        assert!(request_params(&options).is_err());
        options.router = None;
        fs::write(&path, "spec:\n  project: ../lab\n  policies: []\n").unwrap();
        assert!(request_params(&options).is_err());
        fs::write(&path, "policies: []\n").unwrap();
        assert!(request_params(&options).is_err());
        options.router = Some("manual-router".into());
        assert_eq!(request_params(&options).unwrap()["router"], "manual-router");
        options.action = Action::Status;
        options.router = None;
        assert!(request_params(&options).is_ok());
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn project_route_requests_carry_member_routes() {
        let path =
            std::env::temp_dir().join(format!("vz-route-members-{}.yaml", std::process::id()));
        fs::write(
            &path,
            "spec:\n  project: lab\n  routes:\n    - { name: a-b, from: a, to: b, via: r }\n",
        )
        .unwrap();
        let mut options = Options {
            action: Action::Apply,
            router: None,
            config: Some(path.clone()),
            format: Format::Json,
        };
        let params = request_params(&options).unwrap();
        assert_eq!(params["routes"][0]["via"], "r");
        fs::write(&path, "spec:\n  project: lab\n").unwrap();
        assert_eq!(request_params(&options).unwrap()["routes"], json!([]));
        fs::write(&path, "spec:\n  project: lab\n  routes: {}\n").unwrap();
        assert!(request_params(&options).is_err());
        fs::write(&path, "policies: []\n").unwrap();
        options.router = Some("manual-router".into());
        assert!(request_params(&options).unwrap().get("routes").is_none());
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn parses_policy_operations() {
        let options = parse(
            [
                "plan",
                "--config",
                "edge.yaml",
                "--router",
                "edge-router",
                "--format",
                "json",
            ]
            .into_iter()
            .map(str::to_string),
        )
        .unwrap();
        assert_eq!(
            options,
            Options {
                action: Action::Plan,
                router: Some("edge-router".to_string()),
                config: Some(PathBuf::from("edge.yaml")),
                format: Format::Json,
            }
        );
    }

    #[test]
    fn extracts_and_validates_full_environment_policies() {
        let root: Value = serde_yaml::from_str(
            r#"
spec:
  policies:
    - name: dmz-default
      network: dmz
      forward: deny-all
      allow:
        - { to: lan, proto: tcp, ports: [5432] }
        - { to: dmz, proto: icmp }
"#,
        )
        .unwrap();
        let policies = root.pointer("/spec/policies").unwrap();
        validate_policies(policies).unwrap();
        assert_eq!(policies[0]["allow"][0]["ports"][0], 5432);
    }

    #[test]
    fn edge_dmz_example_matches_policy_schema() {
        let root: Value = serde_yaml::from_str(include_str!(
            "../../../examples/edge-dmz/hypernetwork.config.yaml"
        ))
        .unwrap();
        let policies = root.pointer("/spec/policies").unwrap();
        validate_policies(policies).unwrap();
        assert_eq!(policies[0]["name"], "dmz-default");
    }

    #[test]
    fn rejects_ports_for_icmp() {
        let policies = json!([{
            "name": "bad",
            "network": "dmz",
            "forward": "deny-all",
            "allow": [{ "to": "lan", "proto": "icmp", "ports": [80] }]
        }]);
        assert_eq!(
            validate_policies(&policies).unwrap_err().code,
            EXIT_INVALID_INPUT
        );
    }

    #[test]
    fn member_routes_extend_the_envelope_only_when_present() {
        let mut envelope = success_envelope("route.apply", vec![], true, 0);
        add_members(&mut envelope, &json!([]));
        assert!(envelope.get("members").is_none());
        add_members(
            &mut envelope,
            &json!([{"vm_id":"lab/a","routes":[{"destination":"10.2.0.0/24","via":"10.1.0.2"}],"changed":true}]),
        );
        assert_eq!(envelope["members"][0]["vm_id"], "lab/a");
        assert_eq!(
            envelope["summary"]["message"],
            "0 router configuration(s), 0 active allow rule(s), 1 member route(s) on 1 VM(s)"
        );
    }

    #[test]
    fn route_status_envelope_is_cli_v1() {
        let actual = success_envelope(
            "route.status",
            vec![json!({
                "vm_id": "router",
                "changed": false,
                "active": true,
                "forward_policy": "drop",
                "networks": [],
                "policies": [],
                "rules": [],
                "policy_changes": [],
            })],
            false,
            0,
        );
        let expected: Value =
            serde_json::from_str(include_str!("../tests/golden/route-status.json")).unwrap();
        assert_eq!(actual, expected);
    }
}
