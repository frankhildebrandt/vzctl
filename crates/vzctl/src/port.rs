use serde_json::{json, Value};
use std::path::Path;
use std::process::ExitCode;

const API_VERSION: &str = "vzctl.dev/v1";
use crate::exit::{EXIT_SUPERVISOR, EXIT_USAGE};
use crate::failure::Failure;
use crate::supervisor_rpc::{self, CallOptions, ExitPolicy, Timeouts};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Format {
    Human,
    Json,
}

pub(crate) fn command(args: impl Iterator<Item = String>, socket_path: &Path) -> ExitCode {
    let args = args.collect::<Vec<_>>();
    let json = crate::json_requested(&args);
    let mut iter = args.into_iter().peekable();
    let Some(subcommand) = iter.next() else {
        eprintln!("usage: vzctl port list [--project P] [--stack S] [--format human|json]");
        return ExitCode::from(EXIT_USAGE);
    };
    match subcommand.as_str() {
        "list" => match parse_list_options(iter) {
            Ok((format, project, stack)) => list(format, project, stack, socket_path),
            Err(message) => crate::emit_command_failure(json, "port.list", EXIT_USAGE, &message),
        },
        "-h" | "--help" | "help" => {
            eprintln!("usage: vzctl port list [--project P] [--stack S] [--format human|json]");
            ExitCode::from(EXIT_USAGE)
        }
        other => crate::emit_command_failure(
            json,
            "port",
            EXIT_USAGE,
            &format!("unknown port subcommand: {other}"),
        ),
    }
}

fn parse_list_options(
    mut args: impl Iterator<Item = String>,
) -> Result<(Format, Option<String>, Option<String>), String> {
    let mut format = Format::Human;
    let mut project = None;
    let mut stack = None;
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--format" => {
                format = match args.next().as_deref() {
                    Some("human") => Format::Human,
                    Some("json") => Format::Json,
                    Some(value) => return Err(format!("unsupported port list format: {value}")),
                    None => return Err("--format requires human or json".into()),
                };
            }
            "--project" => {
                project = Some(
                    args.next()
                        .filter(|value| !value.is_empty())
                        .ok_or_else(|| "--project requires a value".to_string())?,
                );
            }
            "--stack" => {
                stack = Some(
                    args.next()
                        .filter(|value| !value.is_empty())
                        .ok_or_else(|| "--stack requires a value".to_string())?,
                );
            }
            other => return Err(format!("unknown port list option: {other}")),
        }
    }
    Ok((format, project, stack))
}

fn list(
    format: Format,
    project: Option<String>,
    stack: Option<String>,
    socket_path: &Path,
) -> ExitCode {
    let mut params = serde_json::Map::new();
    if let Some(project) = project {
        params.insert("project".into(), json!(project));
    }
    if let Some(stack) = stack {
        params.insert("stack".into(), json!(stack));
    }
    match rpc(socket_path, "port.list", Value::Object(params)) {
        Ok(result) => {
            let ports = result.get("ports").cloned().unwrap_or_else(|| json!([]));
            match format {
                Format::Human => {
                    if let Some(items) = ports.as_array() {
                        if items.is_empty() {
                            println!("No port forwards");
                        } else {
                            println!("{:<17} {:<18} {:<12} SOURCE", "BIND", "TARGET", "STATE");
                            for item in items {
                                println!(
                                    "{:<17} {:<18} {:<12} {}",
                                    format!(
                                        "{}:{}",
                                        item["bind"].as_str().unwrap_or("127.0.0.1"),
                                        item["host_port"].as_u64().unwrap_or(0)
                                    ),
                                    format!(
                                        "{}:{}",
                                        item["guest_ip"].as_str().unwrap_or("?"),
                                        item["guest_port"].as_u64().unwrap_or(0)
                                    ),
                                    item["state"].as_str().unwrap_or("unknown"),
                                    item["source"].as_str().unwrap_or("-"),
                                );
                            }
                        }
                    }
                    ExitCode::SUCCESS
                }
                Format::Json => {
                    let count = ports.as_array().map(Vec::len).unwrap_or(0);
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&json!({
                            "apiVersion": API_VERSION,
                            "command": "port.list",
                            "status": "ok",
                            "exit_code": 0,
                            "summary": { "count": count },
                            "ports": ports,
                        }))
                        .expect("json")
                    );
                    ExitCode::SUCCESS
                }
            }
        }
        Err(failure) => {
            eprintln!("{}", failure.message);
            if format == Format::Json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&json!({
                        "apiVersion": API_VERSION,
                        "command": "port.list",
                        "status": "fail",
                        "exit_code": failure.code,
                        "summary": { "message": failure.message },
                    }))
                    .expect("json")
                );
            }
            ExitCode::from(failure.code)
        }
    }
}

const PORT_RPC: ExitPolicy = ExitPolicy {
    pass_through_data_exit_code: true,
    ..ExitPolicy::uniform(EXIT_SUPERVISOR, "supervisor error")
};

fn rpc(socket_path: &Path, method: &str, params: Value) -> Result<Value, Failure> {
    let options = CallOptions::new(Timeouts::secs(10)).nullable();
    supervisor_rpc::call_with(socket_path, method, params, options)
        .map_err(|error| error.into_failure(&PORT_RPC))
}
