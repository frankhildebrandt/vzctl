//! A bounded log snapshot of the local part of one validated stack.
mod containers;
#[path = "../../../log_redaction.rs"]
mod redaction;
mod timeline;

use super::{emit_failure, emit_validation_failure, parse_format_arg, Format, API_VERSION};
use crate::config::{config_path, journald_units_for_runtime_vm, validate_path, Environment};
use crate::exit::{EXIT_DEBUG, EXIT_INVALID_INPUT, EXIT_USAGE};
use crate::failure::Failure;
use crate::observability::{validate_inventory, Activity};
use crate::supervisor_rpc::{self, CallOptions, RpcError, Timeouts};
use crate::vm::logs;
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::io;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::mpsc;
use std::time::Duration;
use timeline::{Message, Report, Source};

const COMMAND: &str = "stack.logs";
const DEFAULT_TAIL: usize = 200;
const MAX_TAIL: usize = 1000;
const TIMEOUT: Duration = Duration::from_secs(3);
const MAX_BYTES: usize = 1024 * 1024;

pub(super) fn command(args: &[String], requested: Format, socket: &Path) -> ExitCode {
    if crate::help::first_is_help(args) {
        crate::help::print_stack_logs();
        return ExitCode::SUCCESS;
    }
    let (path, tail, format) = match parse(args) {
        Ok(options) => options,
        Err(error) => {
            emit_failure(requested, COMMAND, &error);
            return ExitCode::from(error.code);
        }
    };
    let env = match validate_path(&path) {
        Ok(env) => env,
        Err(issues) => {
            emit_validation_failure(format, COMMAND, &path, &issues);
            return ExitCode::from(EXIT_INVALID_INPUT);
        }
    };
    let env = match crate::cluster::local_view(env, &crate::state_dir()) {
        Ok(env) => env,
        Err(error) => {
            emit_failure(format, COMMAND, &error);
            return ExitCode::from(error.code);
        }
    };
    collect(&env, socket, tail).emit(&env, format)
}

fn parse(args: &[String]) -> Result<(PathBuf, usize, Format), Failure> {
    let mut path = PathBuf::from(".");
    let mut tail = DEFAULT_TAIL;
    let mut format = Format::Human;
    let mut args = args.iter();
    while let Some(flag) = args.next() {
        let mut value = || {
            args.next()
                .filter(|v| !v.starts_with('-') && !v.is_empty())
                .ok_or_else(|| Failure::new(EXIT_USAGE, format!("{flag} requires a value")))
        };
        match flag.as_str() {
            "-C" | "--config" => path = value()?.into(),
            "--format" => format = parse_format_arg(Some(value()?))?,
            "--tail" => {
                tail = value()?
                    .parse()
                    .ok()
                    .filter(|n| (1..=MAX_TAIL).contains(n))
                    .ok_or_else(|| {
                        Failure::new(EXIT_USAGE, format!("--tail requires 1..{MAX_TAIL}"))
                    })?;
            }
            _ => {
                return Err(Failure::new(
                    EXIT_USAGE,
                    format!("unknown stack logs option: {flag}"),
                ))
            }
        }
    }
    Ok((config_path(&path), tail, format))
}

// Socket read timeouts do not cover connect, and opening a log file on an
// unresponsive volume may block. Neither should prevent later sources.
fn with_deadline<T: Send + 'static>(
    read: impl FnOnce() -> T + Send + 'static,
) -> Result<T, &'static str> {
    let (tx, rx) = mpsc::sync_channel(1);
    std::thread::Builder::new()
        .spawn(move || {
            let _ = tx.send(read());
        })
        .map_err(|_| "cannot start log reader")?;
    rx.recv_timeout(TIMEOUT).map_err(|error| match error {
        mpsc::RecvTimeoutError::Disconnected => "log reader failed",
        mpsc::RecvTimeoutError::Timeout => "timeout",
    })
}

/// Never include an untrusted upstream body or error message in diagnostics.
fn rpc(socket: &Path, method: &'static str, params: Value) -> Result<Value, String> {
    let options = CallOptions::new(Timeouts {
        read: TIMEOUT,
        write: TIMEOUT,
    })
    .bounded(MAX_BYTES);
    let socket = socket.to_owned();
    with_deadline(move || supervisor_rpc::call_with(&socket, method, params, options))?.map_err(
        |error| {
            if matches!(
                error.io_kind(),
                Some(io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock)
            ) {
                return "timeout".into();
            }
            match error {
                RpcError::Remote(remote) => {
                    format!("RPC error {}", remote.code.unwrap_or_default())
                }
                RpcError::ResponseTooLarge(_) => "response too large".into(),
                RpcError::Decode(_) | RpcError::MissingResult => "invalid response".into(),
                _ => "supervisor unavailable".into(),
            }
        },
    )
}

fn collect(env: &Environment, socket: &Path, tail: usize) -> Report {
    let mut report = Report::new(tail);
    if env.spec.vms.is_empty() {
        return report;
    }
    let runtime = rpc(socket, "vm.list", json!({})).and_then(|records| {
        validate_inventory(&records).map_err(|_| "invalid VM inventory".to_owned())?;
        Ok(records)
    });
    let activity = runtime.as_ref().map(|records| Activity::new(env, records));
    for (key, vm) in &env.spec.vms {
        let id = crate::vm_create::runtime_vm_id(&env.spec.project, key);
        let state = activity.as_ref().map(|vms| vms.state(key));
        serial(&id, state == Ok("stopped"), &mut report);
        let vm_source = Source::new(&id, "vm");
        match state {
            Ok("running") => {}
            Ok("stopped") => {
                report.skip(vm_source);
                continue;
            }
            Ok(state) => {
                report.fail(
                    vm_source,
                    format!("VM is {}", redaction::diagnostic_text(state)),
                );
                continue;
            }
            Err(error) => {
                report.fail(vm_source, error.to_string());
                continue;
            }
        }

        // Units come directly from -C. A registry or discovery failure must
        // not hide configured journals, even if a different stack is registered.
        for unit in journald_units_for_runtime_vm(env, &id) {
            guest(socket, &id, "journald", &unit, &mut report);
        }
        if let Err(error) = iwatch(socket, &id, &mut report) {
            report.fail(Source::new(&id, "services"), error);
        }
        if !vm.containers.is_empty() || !vm.compose_files.is_empty() {
            containers::collect(&env.spec.project, key, vm, &mut report);
        }
    }
    report
}

fn serial(id: &str, stopped: bool, report: &mut Report) {
    let source = Source::new(id, "serial");
    let vm_id = id.to_owned();
    let tail = report.tail;
    match with_deadline(move || logs::serial_snapshot(&vm_id, tail, MAX_BYTES as u64)) {
        Ok(Ok((lines, cut))) => report.add(
            source,
            lines.iter().map(|line| Message::parse(line)).collect(),
            cut,
        ),
        Ok(Err(error)) if error.kind() == io::ErrorKind::NotFound && stopped => report.skip(source),
        Ok(Err(error)) => report.fail(source, format!("serial log: {error}")),
        Err(error) => report.fail(source, error),
    }
}

fn iwatch(socket: &Path, id: &str, report: &mut Report) -> Result<(), String> {
    let result = rpc(socket, "vm.agent.services.list", json!({"vm_id": id}))?;
    let services = result["services"]
        .as_array()
        .ok_or("invalid service list")?;
    let mut names = BTreeSet::new();
    let mut invalid = false;
    for service in services {
        if service.get("kind").is_some_and(|kind| kind != "iwatch") {
            continue;
        }
        // Guest publications use DNS labels. They cannot collide with
        // configured journals, whose unit names always contain a dot.
        if let Some(name) = service["name"]
            .as_str()
            .filter(|name| crate::config::valid_dns_label(name))
        {
            names.insert(name);
        } else {
            invalid = true;
        }
    }
    for name in names {
        guest(socket, id, "iwatch", name, report);
    }
    if invalid {
        return Err("invalid iwatch service name".into());
    }
    Ok(())
}

fn guest(socket: &Path, id: &str, kind: &'static str, name: &str, report: &mut Report) {
    let source = Source::service(id, kind, name);
    let params = logs::stack_snapshot_params(id, name, report.tail);
    let response = rpc(socket, "vm.agent.services.http", params).and_then(|result| {
        if result.get("name").is_some_and(|v| v != name)
            || result.get("kind").is_some_and(|v| v != kind)
        {
            return Err("guest source mismatch".into());
        }
        let status = result["status"].as_u64().unwrap_or_default();
        if !(200..300).contains(&status) {
            return Err(format!("HTTP {status}"));
        }
        if result["truncated"] == true {
            return Err("guest response truncated".into());
        }
        logs::snapshot_lines(&result, name).map_err(|_| "invalid guest log response".to_owned())
    });
    let lines = match response {
        Ok(lines) => lines,
        Err(error) => return report.fail(source, error),
    };
    let Some(lines) = lines.as_array() else {
        return report.fail(source, "invalid guest log response");
    };
    let start = lines.len().saturating_sub(report.tail);
    let messages = lines[start..]
        .iter()
        .map(Message::guest)
        .collect::<Option<Vec<_>>>();
    match messages {
        Some(messages) => report.add(source, messages, start > 0),
        None => report.fail(source, "invalid guest log line"),
    }
}
