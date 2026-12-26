//! `vzctl docker`: argument parsing, docker CLI passthrough and the structured
//! (`ps|inspect|start|stop|restart|run`) operations with JSON envelopes.
use super::context::{ensure_context, ssh_command};
use super::exec::{docker_command, docker_output, DockerSession};
use super::manage::ManageOp;
use super::snapshot::LogRead;
use super::API_VERSION;
use super::{default_vm, project, ps};
use crate::exit::{EXIT_OPERATION, EXIT_USAGE};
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
    LogRead {
        key: String,
        read: LogRead,
    },
    Passthrough(Vec<String>),
    /// Selected by `--format json` only.
    Manage(ManageOp),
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
        volumes: Vec<String>,
        cmd: Vec<String>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct ParsedDockerArgs {
    pub(super) project: Option<String>,
    pub(super) format: OutputFormat,
    /// `--no-start`: use the default Docker VM only if it already runs, and
    /// leave its idle clock alone (read-only callers such as the app).
    pub(super) no_start: bool,
    pub(super) op: DockerOp,
}

pub(super) fn parse_docker_args(args: Vec<String>) -> Result<ParsedDockerArgs, String> {
    // Pull global flags from anywhere before an explicit `--` passthrough boundary so
    // UI-appended `--format json` / `--project P` work after the verb.
    let (format, args) = extract_format_flag(args)?;
    let (project, args) = extract_project_flag(args)?;
    let (no_start, args) = extract_switch(args, "--no-start");

    // The pinned log transport is never a general Docker passthrough.
    if args.first().is_some_and(|arg| arg == "--vm") {
        if !no_start
            || project
                .as_deref()
                .is_none_or(default_vm::is_default_project)
        {
            return Err("--vm requires --no-start and an explicit stack --project".into());
        }
        let [_, key, boundary, query @ ..] = args.as_slice() else {
            return Err("--vm requires a VM key and a log query after --".into());
        };
        if !crate::vm_create::valid_vm_id_segment(key) || boundary != "--" {
            return Err("--vm requires a VM key and a log query after --".into());
        }
        return Ok(ParsedDockerArgs {
            project,
            format,
            no_start,
            op: DockerOp::LogRead {
                key: key.clone(),
                read: LogRead::parse(query)?,
            },
        });
    }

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
                    no_start,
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
                    no_start,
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

    if let Some(op) = ManageOp::parse(&rest).filter(|_| format == OutputFormat::Json) {
        return Ok(ParsedDockerArgs {
            project,
            format,
            no_start,
            op: DockerOp::Manage(op),
        });
    }
    let verb = rest[0].as_str();
    if !STRUCTURED_VERBS.contains(&verb) {
        return Ok(ParsedDockerArgs {
            project,
            format,
            no_start,
            op: DockerOp::Passthrough(rest),
        });
    }

    let op = parse_structured_op(verb, &rest[1..])?;
    Ok(ParsedDockerArgs {
        project,
        format,
        no_start,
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

/// Removes `flag` before an explicit `--` boundary; reports whether it was given.
fn extract_switch(args: Vec<String>, flag: &str) -> (bool, Vec<String>) {
    let boundary = args
        .iter()
        .position(|arg| arg == "--")
        .unwrap_or(args.len());
    let given = args[..boundary].iter().any(|arg| arg == flag);
    let kept = args
        .iter()
        .enumerate()
        .filter(|(index, arg)| *index >= boundary || *arg != flag)
        .map(|(_, arg)| arg.clone())
        .collect();
    (given, kept)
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
            for arg in args {
                match arg.as_str() {
                    "-a" | "--all" => all = true,
                    other => return Err(format!("unknown docker ps option: {other}")),
                }
            }
            Ok(DockerOp::Ps { all })
        }
        "inspect" => {
            let mut id = None;
            for arg in args {
                match arg.as_str() {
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
            for arg in args {
                match arg.as_str() {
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
            let mut volumes = Vec::new();
            let mut cmd = Vec::new();
            let mut iter = args.iter().peekable();
            while let Some(arg) = iter.next() {
                match arg.as_str() {
                    "--" => {
                        cmd.extend(iter.cloned());
                        break;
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
                    "-v" | "--volume" => {
                        let value = iter
                            .next()
                            .cloned()
                            .ok_or_else(|| format!("{arg} requires source:target"))?;
                        volumes.push(value);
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
                volumes,
                cmd,
            })
        }
        other => Err(format!("unknown docker verb: {other}")),
    }
}

pub(crate) fn command(args: impl Iterator<Item = String>, state_dir: &Path) -> ExitCode {
    let args = args.collect::<Vec<_>>();
    if let Ok((format, rest)) = extract_format_flag(args.clone()) {
        if rest.first().map(String::as_str) == Some(default_vm::PROJECT) {
            return default_vm::cli::command(&rest[1..], format, state_dir);
        }
    }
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
                "usage: vzctl docker [--project P] [--format human|json] [--no-start] <ps|inspect|start|stop|restart|run> ...\n\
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

    // Resolve only the requested running VM. Neither default selection nor
    // ensure_context (which rewrites shared SSH state) applies to these reads.
    if let DockerOp::LogRead { key, read } = &parsed.op {
        let project = parsed
            .project
            .as_deref()
            .expect("explicit project for --vm");
        return read.run(state_dir, project, key).unwrap_or_else(|error| {
            docker_failure(parsed.format, "docker", EXIT_OPERATION, error)
        });
    }
    let command_name = structured_command(&parsed.op);
    let error_format = if command_name.is_some() {
        parsed.format
    } else {
        OutputFormat::Human
    };

    let cwd = std::env::current_dir().unwrap_or_default();
    let project = project::resolve(parsed.project.clone(), &cwd);
    if default_vm::is_default_project(&project) && !parsed.no_start {
        if let Err(failure) = default_vm::ensure_for_use(state_dir) {
            return docker_failure(
                error_format,
                command_name.unwrap_or("docker"),
                failure.code,
                failure.message,
            );
        }
    }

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

    let ssh_command = ssh_command(state_dir, &project);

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
        op => run_structured_op(&op, &project, &context, &ssh_command, parsed.format)
            .unwrap_or_else(|error| {
                docker_failure(
                    parsed.format,
                    command_name.unwrap_or("docker"),
                    EXIT_OPERATION,
                    error,
                )
            }),
    }
}

/// Human `docker ps` table; SOURCE is `stack`, `compose:{project}` or `manual`.
fn print_ps_table(containers: &[JsonValue]) {
    println!(
        "{:<14} {:<20} {:<24} {:<16} {:<20} STATUS",
        "ID", "NAMES", "IMAGE", "IP", "SOURCE"
    );
    for c in containers {
        let id = c["id"].as_str().unwrap_or("?");
        let ip = c["ip"].as_str().filter(|ip| !ip.is_empty()).unwrap_or("-");
        let source = match (c["source"].as_str(), c["composeProject"].as_str()) {
            (Some("compose"), Some(project)) => format!("compose:{project}"),
            (source, _) => source.unwrap_or("-").to_string(),
        };
        println!(
            "{:<14} {:<20} {:<24} {:<16} {:<20} {}",
            id.get(..12).unwrap_or(id),
            c["names"].as_str().unwrap_or("-"),
            c["image"].as_str().unwrap_or("-"),
            ip,
            source,
            c["status"].as_str().unwrap_or("-"),
        );
    }
}

pub(super) fn print_envelope_or_human(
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
        DockerOp::Manage(op) => Some(op.command()),
        DockerOp::Passthrough(_) | DockerOp::LogRead { .. } => None,
    }
}

pub(super) fn docker_failure(
    format: OutputFormat,
    command: &str,
    code: u8,
    message: String,
) -> ExitCode {
    eprintln!("{message}");
    if format == OutputFormat::Json {
        println!(
            "{}",
            envelope(command, "fail", code, json!({"message": message}))
        );
    }
    ExitCode::from(code)
}

/// First object of the array `docker inspect` prints.
fn inspected_object(stdout: &str) -> Result<JsonValue, String> {
    let parsed = serde_json::from_str(stdout.trim())
        .map_err(|error| format!("docker inspect decode failed: {error}"))?;
    Ok(match parsed {
        JsonValue::Array(mut items) if !items.is_empty() => items.remove(0),
        other => other,
    })
}

/// Runs a structured verb. An `Err` never reached docker or could not be
/// decoded; the caller reports it in the requested format.
fn run_structured_op(
    op: &DockerOp,
    project: &str,
    context: &str,
    ssh_command: &str,
    format: OutputFormat,
) -> Result<ExitCode, String> {
    match op {
        DockerOp::Passthrough(_) | DockerOp::LogRead { .. } => unreachable!("handled by caller"),
        DockerOp::Manage(op) => {
            let session = DockerSession {
                context: context.into(),
                ssh_command: ssh_command.into(),
            };
            let (code, summary) = op.run(&session, project)?;
            Ok(print_envelope_or_human(
                format,
                op.command(),
                code,
                summary,
                || {},
            ))
        }
        DockerOp::Ps { all } => {
            let mut args = vec!["ps".to_string()];
            if *all {
                args.push("--all".into());
            }
            args.push("--format".into());
            args.push("{{json .}}".into());
            let (code, stdout, stderr) = docker_output(context, ssh_command, &args)?;
            if code != 0 {
                let summary = json!({
                    "message": stderr.trim(),
                    "project": project,
                });
                let exit = print_envelope_or_human(format, "docker.ps", code, summary, || {
                    eprint!("{stderr}");
                });
                return Ok(exit);
            }
            let containers = ps::enrich(ps::rows(&stdout), context, ssh_command);
            let summary = json!({
                "message": format!("{} container(s)", containers.len()),
                "project": project,
                "containers": containers,
            });
            let exit = print_envelope_or_human(format, "docker.ps", 0, summary, || {
                if containers.is_empty() {
                    println!("no containers");
                    return;
                }
                print_ps_table(&containers);
            });
            Ok(exit)
        }
        DockerOp::Inspect { id } => {
            let args = vec!["inspect".to_string(), id.clone()];
            let (code, stdout, stderr) = docker_output(context, ssh_command, &args)?;
            if code != 0 {
                let summary = json!({
                    "message": stderr.trim(),
                    "project": project,
                    "id": id,
                });
                let exit = print_envelope_or_human(format, "docker.inspect", code, summary, || {
                    eprint!("{stderr}");
                });
                return Ok(exit);
            }
            let inspect = inspected_object(&stdout)?;
            let summary = json!({
                "message": format!("inspected {id}"),
                "project": project,
                "id": id,
                "inspect": inspect,
            });
            let exit = print_envelope_or_human(format, "docker.inspect", 0, summary, || {
                println!("{stdout}");
            });
            Ok(exit)
        }
        DockerOp::Start { id } | DockerOp::Stop { id } | DockerOp::Restart { id } => {
            let (action, done) = match op {
                DockerOp::Start { .. } => ("start", "started"),
                DockerOp::Stop { .. } => ("stop", "stopped"),
                DockerOp::Restart { .. } => ("restart", "restarted"),
                _ => unreachable!(),
            };
            let command_name = format!("docker.{action}");
            let args = vec![action.to_string(), id.clone()];
            let (code, stdout, stderr) = docker_output(context, ssh_command, &args)?;
            let message = if code == 0 {
                format!("{done} {id}")
            } else {
                stderr.trim().to_string()
            };
            let summary = json!({
                "message": message,
                "project": project,
                "id": id,
                "stdout": stdout.trim(),
            });
            let exit = print_envelope_or_human(format, &command_name, code, summary, || {
                if code == 0 {
                    println!("{}", stdout.trim());
                } else {
                    eprint!("{stderr}");
                }
            });
            Ok(exit)
        }
        DockerOp::Run {
            image,
            name,
            env,
            ports,
            volumes,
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
            for value in volumes {
                args.push("-v".into());
                args.push(value.clone());
            }
            args.push(image.clone());
            args.extend(cmd.iter().cloned());
            let (code, stdout, stderr) = docker_output(context, ssh_command, &args)?;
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
            let exit = print_envelope_or_human(format, "docker.run", code, summary, || {
                if code == 0 {
                    println!("{container_id}");
                } else {
                    eprint!("{stderr}");
                }
            });
            Ok(exit)
        }
    }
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

#[cfg(test)]
mod tests;
