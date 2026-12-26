//! A read-only readiness gate. All selected targets must pass in the same round.
mod observations;
#[cfg(test)]
mod tests;
mod timing;

use super::{parse_format_arg, Format, API_VERSION};
use crate::config::{config_path, validate_path, Environment};
use crate::exit::{
    EXIT_INTERRUPTED, EXIT_INVALID_INPUT, EXIT_SUPERVISOR, EXIT_TIMEOUT, EXIT_USAGE,
};
use crate::failure::Failure;
use crate::observability::{validate_inventory, Activity};
use observations::{inventory, observe, Observation};
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::time::{Duration, Instant};
use timing::{Budget, Clock};

const DEFAULT_TIMEOUT: Duration = Duration::from_secs(120);
const RETRY_DELAY: Duration = Duration::from_millis(500);
const COMMAND: &str = "stack.wait";

#[derive(Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Probe,
    Claim,
}

impl Kind {
    fn label(self) -> &'static str {
        match self {
            Self::Probe => "probe",
            Self::Claim => "claim",
        }
    }
}

#[derive(Serialize)]
struct Target {
    kind: Kind,
    name: String,
    #[serde(flatten)]
    last: Observation,
    elapsed_ms: u64,
    checked_in_last_round: bool,
}

struct Options {
    directory: PathBuf,
    timeout: Duration,
    targets: Vec<Target>,
}

fn parse(args: &[String]) -> Result<Options, Failure> {
    let mut directory = PathBuf::from(".");
    let mut timeout = DEFAULT_TIMEOUT;
    let mut targets = Vec::new();
    let mut seen = HashSet::new();
    let mut args = args.iter();
    while let Some(flag) = args.next() {
        let mut value = || {
            args.next()
                .filter(|value| !value.starts_with("--") && value.as_str() != "-C")
                .ok_or_else(|| Failure::new(EXIT_USAGE, format!("{flag} requires a value")))
        };
        match flag.as_str() {
            "-C" | "--config" => directory = PathBuf::from(value()?),
            "--format" => {
                parse_format_arg(args.next())?;
            }
            "--timeout" => {
                let seconds = value()?
                    .parse::<u32>()
                    .ok()
                    .filter(|n| *n > 0)
                    .ok_or_else(|| {
                        Failure::new(
                            EXIT_INVALID_INPUT,
                            "--timeout requires positive whole seconds",
                        )
                    })?;
                timeout = Duration::from_secs(seconds.into());
            }
            "--probe" | "--claim" => {
                let name = value()?;
                let kind = if flag == "--probe" {
                    Kind::Probe
                } else {
                    Kind::Claim
                };
                if seen.insert((kind, name)) {
                    targets.push(Target {
                        kind,
                        name: name.clone(),
                        last: Observation::new("Unknown", "NotChecked"),
                        elapsed_ms: 0,
                        checked_in_last_round: false,
                    });
                }
            }
            _ => {
                return Err(Failure::new(
                    EXIT_USAGE,
                    format!("unknown stack wait option: {flag}"),
                ))
            }
        }
    }
    if targets.is_empty() {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            "select at least one --probe or --claim",
        ));
    }
    Ok(Options {
        directory,
        timeout,
        targets,
    })
}

fn load(directory: &Path) -> Result<Environment, Failure> {
    let path = config_path(directory);
    let environment = validate_path(&path).map_err(|_| {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("invalid {}; run vzctl validate for details", path.display()),
        )
    })?;
    crate::cluster::local_view(environment, &crate::state_dir())
}

fn validate_selection(environment: &Environment, targets: &[Target]) -> Result<(), Failure> {
    for target in targets {
        let known = match target.kind {
            Kind::Probe => environment
                .spec
                .observability
                .probes
                .iter()
                .any(|p| p.name == target.name),
            Kind::Claim => environment.spec.service_claims.contains_key(&target.name),
        };
        if !known {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                format!(
                    "unknown {} {:?} in this stack",
                    target.kind.label(),
                    target.name
                ),
            ));
        }
    }
    Ok(())
}

fn poll<C: Clock>(
    budget: &Budget<C>,
    targets: &mut [Target],
    mut snapshot: impl FnMut() -> Result<Value, Failure>,
    mut inspect: impl FnMut(&Target, &Value) -> Result<Observation, Failure>,
) -> Result<(), Failure> {
    loop {
        budget.remaining()?;
        // Keep the last observation on a partial round, but never let a
        // previous Ready count towards the current decision.
        for target in targets.iter_mut() {
            target.checked_in_last_round = false;
        }
        let runtime = snapshot();
        budget.remaining()?;
        let runtime = runtime?;
        validate_inventory(&runtime)
            .map_err(|(message, _)| Failure::new(EXIT_SUPERVISOR, message))?;
        for target in targets.iter_mut() {
            budget.remaining()?;
            let result = inspect(target, &runtime);
            // Even a positive result is too late at or beyond the deadline.
            budget.remaining()?;
            target.last = result?;
            target.elapsed_ms = budget.clock.elapsed().as_millis() as u64;
            target.checked_in_last_round = true;
        }
        let remaining = budget.remaining()?;
        if targets.iter().all(|target| target.last.state == "Ready") {
            return Ok(());
        }
        budget.clock.sleep(RETRY_DELAY.min(remaining));
    }
}

fn run(options: &mut Options, socket: &Path, start: Instant) -> Result<(), Failure> {
    let budget = Budget::start(start, options.timeout)?;
    let directory = options.directory.clone();
    let environment = Arc::new(budget.blocking(move |_| load(&directory))?);
    validate_selection(&environment, &options.targets)?;
    poll(
        &budget,
        &mut options.targets,
        || inventory(&budget, socket),
        |target, runtime| {
            let activity = Activity::new(&environment, runtime);
            observe(&budget, &environment, &activity, socket, target)
        },
    )
}

pub(super) fn command(args: &[String], format: Format, socket: &Path) -> ExitCode {
    if crate::help::handled(args, "stack") {
        return ExitCode::SUCCESS;
    }
    let start = Instant::now();
    let mut options = match parse(args) {
        Ok(options) => options,
        Err(failure) => {
            super::emit_failure(format, COMMAND, &failure);
            return ExitCode::from(failure.code);
        }
    };
    let result = run(&mut options, socket, start);
    let elapsed_ms = start.elapsed().as_millis() as u64;
    let (code, message) = match &result {
        Ok(()) => (0, "all selected targets are ready"),
        Err(failure) => (failure.code, failure.message.as_str()),
    };
    for target in &mut options.targets {
        if target.last.reason == "NotChecked" {
            target.elapsed_ms = elapsed_ms;
            target.last.reason = match code {
                EXIT_TIMEOUT => "Timeout",
                EXIT_INTERRUPTED => "Interrupted",
                EXIT_SUPERVISOR => "SupervisorUnavailable",
                _ => "NotChecked",
            }
            .to_string();
        }
    }
    if format == Format::Json {
        let mut envelope = json!({
            "apiVersion": API_VERSION, "command": COMMAND,
            "status": if code == 0 { "ok" } else { "fail" }, "exit_code": code,
            "summary": {"message": message, "elapsed_ms": elapsed_ms, "timeout_seconds": options.timeout.as_secs()},
            "targets": options.targets,
        });
        if code != 0 {
            envelope["error"] = json!({"code": code, "message": message});
        }
        println!("{envelope}");
    } else {
        for target in &options.targets {
            let last = &target.last;
            let vm = last
                .vm
                .as_ref()
                .zip(last.vm_state.as_ref())
                .map(|(vm, state)| format!(", {vm} {state}"))
                .unwrap_or_default();
            let previous = if !target.checked_in_last_round && last.state != "Unknown" {
                ", previous round"
            } else {
                ""
            };
            println!(
                "{} {}: {} ({}{vm}, {} ms{previous})",
                target.kind.label(),
                target.name,
                last.state,
                last.reason,
                target.elapsed_ms
            );
        }
        if code == 0 {
            println!("{message} ({elapsed_ms} ms)");
        } else {
            eprintln!("{message} ({elapsed_ms} ms)");
        }
    }
    ExitCode::from(code)
}
