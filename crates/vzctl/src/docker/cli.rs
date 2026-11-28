//! `vzctl docker`: argument parsing, docker CLI passthrough and the structured
//! (`ps|inspect|start|stop|restart|run`) operations with JSON envelopes.
use super::*;
use crate::exit::{EXIT_INVALID_INPUT, EXIT_OPERATION, EXIT_USAGE};
use crate::supervisor_rpc::{self, CallOptions, RpcError, Timeouts};
use serde_json::{json, Value as JsonValue};
use std::path::Path;
use std::process::ExitCode;

const STRUCTURED_VERBS: &[&str] = &["ps", "inspect", "start", "stop", "restart", "run"];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum OutputFormat {
    Human,
    Json,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum DockerOp {
    Passthrough(Vec<String>),
    Ps {
        all: bool,
    },
    Inspect {
        id: String,
    },
    Start {
        id: String,
    },
    Stop {
        id: String,
    },
    Restart {
        id: String,
    },
    Run {
        image: String,
        name: Option<String>,
        env: Vec<String>,
        ports: Vec<String>,
        cmd: Vec<String>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct ParsedDockerArgs {
    pub(super) project: Option<String>,
    pub(super) format: OutputFormat,
    pub(super) op: DockerOp,
}

pub(super) fn parse_docker_args(args: Vec<String>) -> Result<ParsedDockerArgs, String> {
    // Pull global flags from anywhere before an explicit `--` passthrough boundary so
    // UI-appended `--format json` / `--project P` work after the verb.
    let (format, args) = extract_format_flag(args)?;
    let (project, args) = extract_project_flag(args)?;

    let mut rest = Vec::new();
    let mut iter = args.into_iter();

    if let Some(arg) = iter.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                return Err("help".into());
            }
            "--" => {
                rest.extend(iter);
                return Ok(ParsedDockerArgs {
                    project,
                    format,
                    op: DockerOp::Passthrough(rest),
                });
            }
            other if other.starts_with('-') => {
                // Global-looking flags already handled; remaining dash args before a
                // verb are passthrough (legacy `vzctl docker -a` / compose flags).
                rest.push(arg);
                rest.extend(iter);
                return Ok(ParsedDockerArgs {
                    project,
                    format,
                    op: DockerOp::Passthrough(rest),
                });
            }
            _ => {
                rest.push(arg);
                rest.extend(iter);
            }
        }
    }

    if rest.is_empty() {
        return Err("usage".into());
    }

    let verb = rest[0].as_str();
    if !STRUCTURED_VERBS.contains(&verb) {
        return Ok(ParsedDockerArgs {
            project,
            format,
            op: DockerOp::Passthrough(rest),
        });
    }

    let op = parse_structured_op(verb, &rest[1..])?;
    Ok(ParsedDockerArgs {
        project,
        format,
        op,
    })
}

fn extract_format_flag(args: Vec<String>) -> Result<(OutputFormat, Vec<String>), String> {
    let mut format = OutputFormat::Human;
    let mut out = Vec::with_capacity(args.len());
    let mut iter = args.into_iter();
    while let Some(arg) = iter.next() {
        if arg == "--" {
            out.push(arg);
            out.extend(iter);
            break;
        }
        if arg == "--format" {
            let value = iter.next().unwrap_or_default();
            format = match value.as_str() {
                "json" => OutputFormat::Json,
                "human" => OutputFormat::Human,
                "" => return Err("--format requires human or json".into()),
                other => return Err(format!("unsupported --format: {other}")),
            };
            continue;
        }
        out.push(arg);
    }
    Ok((format, out))
}

fn extract_project_flag(args: Vec<String>) -> Result<(Option<String>, Vec<String>), String> {
    let mut project = None;
    let mut out = Vec::with_capacity(args.len());
    let mut iter = args.into_iter();
    while let Some(arg) = iter.next() {
        if arg == "--" {
            out.push(arg);
            out.extend(iter);
            break;
        }
        if arg == "--project" {
            let value = iter.next().unwrap_or_default();
            if value.is_empty() {
                return Err("--project requires a value".into());
            }
            project = Some(value);
            continue;
        }
        out.push(arg);
    }
    Ok((project, out))
}

fn parse_structured_op(verb: &str, args: &[String]) -> Result<DockerOp, String> {
    match verb {
        "ps" => {
            let mut all = false;
            let mut iter = args.iter();
            while let Some(arg) = iter.next() {
                match arg.as_str() {
                    "-a" | "--all" => all = true,
                    "--format" => {
                        let _ = iter.next();
                    }
                    other => return Err(format!("unknown docker ps option: {other}")),
                }
            }
            Ok(DockerOp::Ps { all })
        }
        "inspect" => {
            let mut id = None;
            let mut iter = args.iter();
            while let Some(arg) = iter.next() {
                match arg.as_str() {
                    "--format" => {
                        let _ = iter.next();
                    }
                    other if other.starts_with('-') => {
                        return Err(format!("unknown docker inspect option: {other}"));
                    }
                    other if id.is_none() => id = Some(other.to_string()),
                    other => return Err(format!("unexpected argument: {other}")),
                }
            }
            let id = id.ok_or_else(|| "docker inspect requires a container id".to_string())?;
            Ok(DockerOp::Inspect { id })
        }
        "start" | "stop" | "restart" => {
            let mut id = None;
            let mut iter = args.iter();
            while let Some(arg) = iter.next() {
                match arg.as_str() {
                    "--format" => {
                        let _ = iter.next();
                    }
                    other if other.starts_with('-') => {
                        return Err(format!("unknown docker {verb} option: {other}"));
                    }
                    other if id.is_none() => id = Some(other.to_string()),
                    other => return Err(format!("unexpected argument: {other}")),
                }
            }
            let id = id.ok_or_else(|| format!("docker {verb} requires a container id"))?;
            Ok(match verb {
                "start" => DockerOp::Start { id },
                "stop" => DockerOp::Stop { id },
                _ => DockerOp::Restart { id },
            })
        }
        "run" => {
            let mut image = None;
            let mut name = None;
            let mut env = Vec::new();
            let mut ports = Vec::new();
            let mut cmd = Vec::new();
            let mut iter = args.iter().peekable();
            while let Some(arg) = iter.next() {
                match arg.as_str() {
                    "--" => {
                        cmd.extend(iter.cloned());
                        break;
                    }
                    "--format" => {
                        let _ = iter.next();
                    }
                    "--image" => {
                        let value = iter
                            .next()
                            .cloned()
                            .ok_or_else(|| "--image requires a value".to_string())?;
                        image = Some(value);
                    }
                    "--name" => {
                        let value = iter
                            .next()
                            .cloned()
                            .ok_or_else(|| "--name requires a value".to_string())?;
                        name = Some(value);
                    }
                    "-e" | "--env" => {
                        let value = iter
                            .next()
                            .cloned()
                            .ok_or_else(|| format!("{arg} requires KEY=VALUE"))?;
                        env.push(value);
                    }
                    "-p" | "--publish" => {
                        let value = iter
                            .next()
                            .cloned()
                            .ok_or_else(|| format!("{arg} requires host:guest"))?;
                        ports.push(value);
                    }
                    other if other.starts_with('-') => {
                        return Err(format!("unknown docker run option: {other}"));
                    }
                    other if image.is_none() => {
                        // Allow positional image for convenience.
                        image = Some(other.to_string());
                    }
                    other => {
                        cmd.push(other.to_string());
                        cmd.extend(iter.cloned());
                        break;
                    }
                }
            }
            let image = image.ok_or_else(|| "docker run requires --image".to_string())?;
            Ok(DockerOp::Run {
                image,
                name,
                env,
                ports,
                cmd,
            })
        }
        other => Err(format!("unknown docker verb: {other}")),
    }
}

pub(crate) fn command(
    args: impl Iterator<Item = String>,
    state_dir: &Path,
    socket_path: &Path,
) -> ExitCode {
    let args = args.collect::<Vec<_>>();
    let requested = if args
        .windows(2)
        .any(|pair| pair[0] == "--format" && pair[1] == "json")
    {
        OutputFormat::Json
    } else {
        OutputFormat::Human
    };
    let parsed = match parse_docker_args(args) {
        Ok(parsed) => parsed,
        Err(error) if error == "help" => {
            crate::help::print_topic("docker");
            return ExitCode::SUCCESS;
        }
        Err(error) if error == "usage" => {
            eprintln!(
                "usage: vzctl docker [--project P] [--format human|json] <ps|inspect|start|stop|restart|run> ...\n\
                 \x20      vzctl docker [--project P] [--] <docker-args...>"
            );
            return docker_failure(
                requested,
                "docker",
                EXIT_USAGE,
                "missing docker command".into(),
            );
        }
        Err(error) => return docker_failure(requested, "docker", EXIT_USAGE, error),
    };

    let command_name = structured_command(&parsed.op);
    let error_format = if command_name.is_some() {
        parsed.format
    } else {
        OutputFormat::Human
    };

    let project = match parsed
        .project
        .clone()
        .or_else(|| infer_project(socket_path))
    {
        Some(project) => project,
        None => {
            return docker_failure(
                error_format,
                command_name.unwrap_or("docker"),
                EXIT_INVALID_INPUT,
                "cannot determine project; pass --project".into(),
            );
        }
    };

    let context = match ensure_context(&project, state_dir, None) {
        Ok(name) => name,
        Err(error) => {
            return docker_failure(
                error_format,
                command_name.unwrap_or("docker"),
                EXIT_OPERATION,
                error,
            );
        }
    };

    let private_key = project_docker_dir(state_dir, &project).join("id_ed25519");
    let ssh_config = ssh_config_path(state_dir, &project);
    let ssh_command = format!(
        "ssh -F \"{}\" -i \"{}\" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new",
        ssh_config.display(),
        private_key.display()
    );

    match parsed.op {
        DockerOp::Passthrough(passthrough) => {
            if passthrough.is_empty() {
                eprintln!("usage: vzctl docker [--project P] [--] <docker-args...>");
                return ExitCode::from(EXIT_USAGE);
            }
            let status = match docker_command() {
                Ok(mut cmd) => cmd
                    .arg("--context")
                    .arg(&context)
                    .args(&passthrough)
                    .env("DOCKER_SSH_COMMAND", ssh_command)
                    .status(),
                Err(error) => {
                    eprintln!("{error}");
                    return ExitCode::from(EXIT_OPERATION);
                }
            };
            match status {
                Ok(status) => ExitCode::from(status.code().unwrap_or(1) as u8),
                Err(error) => {
                    eprintln!("docker failed: {error}");
                    ExitCode::from(EXIT_OPERATION)
                }
            }
        }
        op => run_structured_op(&op, &project, &context, &ssh_command, parsed.format),
    }
}

pub(super) fn parse_ndjson_containers(stdout: &str) -> Vec<JsonValue> {
    stdout
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .filter_map(|line| serde_json::from_str::<JsonValue>(line).ok())
        .map(normalize_container_row)
        .collect()
}

fn normalize_container_row(raw: JsonValue) -> JsonValue {
    let id = raw
        .get("ID")
        .or_else(|| raw.get("Id"))
        .cloned()
        .unwrap_or(JsonValue::Null);
    let names = raw
        .get("Names")
        .or_else(|| raw.get("Name"))
        .cloned()
        .unwrap_or(JsonValue::Null);
    let image = raw.get("Image").cloned().unwrap_or(JsonValue::Null);
    let status = raw.get("Status").cloned().unwrap_or(JsonValue::Null);
    let state = raw.get("State").cloned().unwrap_or(JsonValue::Null);
    let ports = raw.get("Ports").cloned().unwrap_or(JsonValue::Null);
    let command = raw.get("Command").cloned().unwrap_or(JsonValue::Null);
    let ip = container_ip_from_raw(&raw);
    json!({
        "id": id,
        "names": names,
        "image": image,
        "status": status,
        "state": state,
        "ports": ports,
        "command": command,
        "ip": ip,
        "raw": raw,
    })
}

fn container_ip_from_raw(raw: &JsonValue) -> JsonValue {
    if let Some(ip) = raw.get("IPAddress").and_then(|v| v.as_str()) {
        if !ip.is_empty() {
            return JsonValue::String(ip.to_string());
        }
    }
    if let Some(networks) = raw
        .pointer("/NetworkSettings/Networks")
        .and_then(|v| v.as_object())
    {
        let ips: Vec<String> = networks
            .values()
            .filter_map(|net| net.get("IPAddress").and_then(|v| v.as_str()))
            .filter(|ip| !ip.is_empty())
            .map(str::to_string)
            .collect();
        if !ips.is_empty() {
            return JsonValue::String(ips.join(", "));
        }
    }
    JsonValue::String(String::new())
}

fn enrich_containers_with_ips(
    mut containers: Vec<JsonValue>,
    context: &str,
    ssh_command: &str,
) -> Vec<JsonValue> {
    let ids: Vec<String> = containers
        .iter()
        .filter_map(|c| c.get("id").and_then(|v| v.as_str()))
        .filter(|id| !id.is_empty())
        .map(str::to_string)
        .collect();
    if ids.is_empty() {
        return containers;
    }
    let mut args = vec!["inspect".to_string()];
    args.extend(ids.iter().cloned());
    let Ok((0, stdout, _)) = docker_output(context, ssh_command, &args) else {
        return containers;
    };
    let Ok(inspected) = serde_json::from_str::<JsonValue>(&stdout) else {
        return containers;
    };
    let Some(list) = inspected.as_array() else {
        return containers;
    };
    let mut by_id: std::collections::HashMap<String, String> = std::collections::HashMap::new();
    for item in list {
        let Some(id) = item.get("Id").and_then(|v| v.as_str()) else {
            continue;
        };
        let ip = container_ip_from_raw(item);
        if let Some(ip) = ip.as_str() {
            if !ip.is_empty() {
                by_id.insert(id.to_string(), ip.to_string());
                if id.len() > 12 {
                    by_id.insert(id[..12].to_string(), ip.to_string());
                }
            }
        }
    }
    for container in &mut containers {
        let Some(id) = container.get("id").and_then(|v| v.as_str()) else {
            continue;
        };
        let ip = by_id
            .get(id)
            .or_else(|| {
                if id.len() >= 12 {
                    by_id.get(&id[..12])
                } else {
                    None
                }
            })
            .cloned()
            .unwrap_or_default();
        if let Some(obj) = container.as_object_mut() {
            obj.insert("ip".into(), JsonValue::String(ip));
        }
    }
    containers
}

fn print_envelope_or_human(
    format: OutputFormat,
    command: &str,
    exit_code: u8,
    summary: JsonValue,
    human: impl FnOnce(),
) -> ExitCode {
    let status = if exit_code == 0 { "ok" } else { "fail" };
    let body = envelope(command, status, exit_code, summary);
    match format {
        OutputFormat::Json => {
            println!("{body}");
        }
        OutputFormat::Human => human(),
    }
    ExitCode::from(exit_code)
}

fn structured_command(op: &DockerOp) -> Option<&'static str> {
    match op {
        DockerOp::Ps { .. } => Some("docker.ps"),
        DockerOp::Inspect { .. } => Some("docker.inspect"),
        DockerOp::Start { .. } => Some("docker.start"),
        DockerOp::Stop { .. } => Some("docker.stop"),
        DockerOp::Restart { .. } => Some("docker.restart"),
        DockerOp::Run { .. } => Some("docker.run"),
        DockerOp::Passthrough(_) => None,
    }
}

fn docker_failure(format: OutputFormat, command: &str, code: u8, message: String) -> ExitCode {
    eprintln!("{message}");
    if format == OutputFormat::Json {
        println!(
            "{}",
            envelope(command, "fail", code, json!({"message": message}))
        );
    }
    ExitCode::from(code)
}

fn run_structured_op(
    op: &DockerOp,
    project: &str,
    context: &str,
    ssh_command: &str,
    format: OutputFormat,
) -> ExitCode {
    match op {
        DockerOp::Passthrough(_) => unreachable!("passthrough handled by caller"),
        DockerOp::Ps { all } => {
            let mut args = vec!["ps".to_string()];
            if *all {
                args.push("--all".into());
            }
            args.push("--format".into());
            args.push("{{json .}}".into());
            let (code, stdout, stderr) = match docker_output(context, ssh_command, &args) {
                Ok(v) => v,
                Err(error) => {
                    return docker_failure(
                        format,
                        structured_command(op).unwrap_or("docker"),
                        EXIT_OPERATION,
                        error,
                    );
                }
            };
            if code != 0 {
                let summary = json!({
                    "message": stderr.trim(),
                    "project": project,
                });
                return print_envelope_or_human(format, "docker.ps", code, summary, || {
                    eprint!("{stderr}");
                });
            }
            let containers =
                enrich_containers_with_ips(parse_ndjson_containers(&stdout), context, ssh_command);
            let summary = json!({
                "message": format!("{} container(s)", containers.len()),
                "project": project,
                "containers": containers,
            });
            print_envelope_or_human(format, "docker.ps", 0, summary, || {
                if containers.is_empty() {
                    println!("no containers");
                    return;
                }
                println!(
                    "{:<14} {:<20} {:<24} {:<16} STATUS",
                    "ID", "NAMES", "IMAGE", "IP"
                );
                for c in &containers {
                    let id = c["id"].as_str().unwrap_or("?");
                    let short = if id.len() > 12 { &id[..12] } else { id };
                    let ip = c["ip"].as_str().unwrap_or("-");
                    let ip = if ip.is_empty() { "-" } else { ip };
                    println!(
                        "{:<14} {:<20} {:<24} {:<16} {}",
                        short,
                        c["names"].as_str().unwrap_or("-"),
                        c["image"].as_str().unwrap_or("-"),
                        ip,
                        c["status"].as_str().unwrap_or("-"),
                    );
                }
            })
        }
        DockerOp::Inspect { id } => {
            let args = vec!["inspect".to_string(), id.clone()];
            let (code, stdout, stderr) = match docker_output(context, ssh_command, &args) {
                Ok(v) => v,
                Err(error) => {
                    return docker_failure(
                        format,
                        structured_command(op).unwrap_or("docker"),
                        EXIT_OPERATION,
                        error,
                    );
                }
            };
            if code != 0 {
                let summary = json!({
                    "message": stderr.trim(),
                    "project": project,
                    "id": id,
                });
                return print_envelope_or_human(format, "docker.inspect", code, summary, || {
                    eprint!("{stderr}");
                });
            }
            let parsed: JsonValue = match serde_json::from_str(stdout.trim()) {
                Ok(v) => v,
                Err(error) => {
                    eprintln!("docker inspect decode failed: {error}");
                    return ExitCode::from(EXIT_OPERATION);
                }
            };
            let inspect = match parsed {
                JsonValue::Array(mut items) if !items.is_empty() => items.remove(0),
                other => other,
            };
            let summary = json!({
                "message": format!("inspected {id}"),
                "project": project,
                "id": id,
                "inspect": inspect,
            });
            print_envelope_or_human(format, "docker.inspect", 0, summary, || {
                println!("{stdout}");
            })
        }
        DockerOp::Start { id } | DockerOp::Stop { id } | DockerOp::Restart { id } => {
            let action = match op {
                DockerOp::Start { .. } => "start",
                DockerOp::Stop { .. } => "stop",
                DockerOp::Restart { .. } => "restart",
                _ => unreachable!(),
            };
            let command_name = format!("docker.{action}");
            let args = vec![action.to_string(), id.clone()];
            let (code, stdout, stderr) = match docker_output(context, ssh_command, &args) {
                Ok(v) => v,
                Err(error) => {
                    return docker_failure(
                        format,
                        structured_command(op).unwrap_or("docker"),
                        EXIT_OPERATION,
                        error,
                    );
                }
            };
            let message = if code == 0 {
                format!("{action}ed {id}")
            } else {
                stderr.trim().to_string()
            };
            let summary = json!({
                "message": message,
                "project": project,
                "id": id,
                "stdout": stdout.trim(),
            });
            print_envelope_or_human(format, &command_name, code, summary, || {
                if code == 0 {
                    println!("{}", stdout.trim());
                } else {
                    eprint!("{stderr}");
                }
            })
        }
        DockerOp::Run {
            image,
            name,
            env,
            ports,
            cmd,
        } => {
            let mut args = vec!["run".to_string(), "-d".into()];
            if let Some(name) = name {
                args.push("--name".into());
                args.push(name.clone());
            }
            for value in env {
                args.push("-e".into());
                args.push(value.clone());
            }
            for value in ports {
                args.push("-p".into());
                args.push(value.clone());
            }
            args.push(image.clone());
            args.extend(cmd.iter().cloned());
            let (code, stdout, stderr) = match docker_output(context, ssh_command, &args) {
                Ok(v) => v,
                Err(error) => {
                    return docker_failure(
                        format,
                        structured_command(op).unwrap_or("docker"),
                        EXIT_OPERATION,
                        error,
                    );
                }
            };
            let container_id = stdout.trim().to_string();
            let summary = if code == 0 {
                json!({
                    "message": format!("started {container_id}"),
                    "project": project,
                    "container_id": container_id,
                    "image": image,
                })
            } else {
                json!({
                    "message": stderr.trim(),
                    "project": project,
                    "image": image,
                })
            };
            print_envelope_or_human(format, "docker.run", code, summary, || {
                if code == 0 {
                    println!("{container_id}");
                } else {
                    eprint!("{stderr}");
                }
            })
        }
    }
}

fn infer_project(socket_path: &Path) -> Option<String> {
    let response = rpc(socket_path, "net.list", json!({})).ok()?;
    response["attachments"]
        .as_array()?
        .iter()
        .find_map(|attachment| {
            let labels = attachment.get("labels")?.as_object()?;
            if labels.get("managed-by")?.as_str()? == "vzctl" {
                attachment.get("project")?.as_str().map(str::to_string)
            } else {
                None
            }
        })
}

fn rpc(socket_path: &Path, method: &str, params: JsonValue) -> Result<JsonValue, RpcError> {
    let options = CallOptions::new(Timeouts::secs(5)).nullable();
    supervisor_rpc::call_with(socket_path, method, params, options)
}

pub(super) fn envelope(command: &str, status: &str, exit_code: u8, summary: JsonValue) -> String {
    serde_json::to_string_pretty(&json!({
        "apiVersion": API_VERSION,
        "command": command,
        "status": status,
        "exit_code": exit_code,
        "summary": summary,
    }))
    .expect("envelope serializes")
}
