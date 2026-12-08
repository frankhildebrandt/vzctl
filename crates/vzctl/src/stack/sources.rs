//! `vzctl stack sources status|fetch|pull|update`: Git sources of a stack
//! (`spec.sources`). Reports never fail on a single broken source; its state
//! is `error` with a message instead.
use super::{
    emit_failure, emit_success, emit_validation_failure, next_value, parse_format_arg, Format,
};
use crate::config::{config_path, validate_path, Environment};
use crate::exit::{EXIT_INVALID_INPUT, EXIT_OPERATION, EXIT_USAGE};
use crate::failure::Failure;
use crate::sources::{
    checkouts, declared_hooks, fetch, hooks_hash, inspect, pull, update, Checkout, PullOutcome,
    PullResult, SourceStatus, UpdateRequest, UpdateResult,
};
use serde_json::json;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

const ACTIONS: &[&str] = &["status", "fetch", "pull", "update"];

pub(super) fn usage() -> &'static str {
    "usage: vzctl stack sources status|fetch|pull [name…] [-C path] [--format human|json]\n       vzctl stack sources update [name…] [--confirm] [--trusted-hooks HASH] [-C path] [--format human|json]"
}

pub(super) fn command(args: &[String], requested_format: Format) -> ExitCode {
    let Some(action) = args
        .first()
        .filter(|action| ACTIONS.contains(&action.as_str()))
    else {
        return fail(
            requested_format,
            "stack.sources",
            Failure::new(EXIT_USAGE, usage()),
        );
    };
    let label = format!("stack.sources.{action}");
    let options = match parse(&args[1..], action == "update") {
        Ok(options) => options,
        Err(failure) => return fail(requested_format, &label, failure),
    };
    let config_file = config_path(&options.config);
    let environment = match validate_path(&config_file) {
        Ok(environment) => environment,
        Err(issues) => {
            emit_validation_failure(options.format, &label, &config_file, &issues);
            return ExitCode::from(EXIT_INVALID_INPUT);
        }
    };
    let state_dir = crate::state_dir();
    let checkouts = match checkouts(
        &environment,
        &config_dir(&config_file),
        &state_dir,
        &options.names,
    ) {
        Ok(checkouts) => checkouts,
        Err(message) => return fail(options.format, &label, Failure::new(EXIT_USAGE, message)),
    };
    let context = Context {
        format: options.format,
        label: &label,
        environment: &environment,
        checkouts: &checkouts,
    };
    match action.as_str() {
        "fetch" => context.report(checkouts.iter().map(fetch).collect()),
        "pull" => context.pull_all(),
        "update" => context.update(&config_file, &options),
        _ => context.report(checkouts.iter().map(inspect).collect()),
    }
}

struct Options {
    config: PathBuf,
    format: Format,
    names: Vec<String>,
    confirm: bool,
    trusted_hooks: Option<String>,
}

fn parse(args: &[String], is_update: bool) -> Result<Options, Failure> {
    let mut options = Options {
        config: PathBuf::from("."),
        format: Format::Human,
        names: Vec::new(),
        confirm: false,
        trusted_hooks: None,
    };
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "-C" | "--config" => {
                options.config = PathBuf::from(next_value(args, index + 1, "-C requires a path")?);
                index += 2;
            }
            "--format" => {
                options.format = parse_format_arg(args.get(index + 1))?;
                index += 2;
            }
            "--confirm" if is_update => {
                options.confirm = true;
                index += 1;
            }
            "--trusted-hooks" if is_update => {
                options.trusted_hooks = Some(next_value(
                    args,
                    index + 1,
                    "--trusted-hooks requires a hash",
                )?);
                index += 2;
            }
            flag if flag.starts_with('-') => {
                return Err(Failure::new(
                    EXIT_USAGE,
                    format!("unknown stack sources option: {flag}"),
                ))
            }
            name => {
                options.names.push(name.to_string());
                index += 1;
            }
        }
    }
    Ok(options)
}

/// Absolute directory of the config file, so reported checkout paths are stable.
fn config_dir(config_file: &Path) -> PathBuf {
    let parent = config_file
        .parent()
        .filter(|dir| !dir.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    std::fs::canonicalize(parent).unwrap_or_else(|_| parent.to_path_buf())
}

struct Context<'a> {
    format: Format,
    label: &'a str,
    environment: &'a Environment,
    checkouts: &'a [Checkout],
}

impl Context<'_> {
    /// Status payload: sources plus the declared hooks and their trust hash,
    /// so a client can show the exact commands before trusting them.
    fn report(&self, sources: Vec<SourceStatus>) -> ExitCode {
        let message = sources
            .iter()
            .map(human_line)
            .collect::<Vec<_>>()
            .join("\n");
        let message = if message.is_empty() {
            "no sources declared".to_string()
        } else {
            message
        };
        let payload = json!({
            "project": self.environment.spec.project,
            "sources": sources,
            "hooks": declared_hooks(self.environment),
            "hooks_hash": hooks_hash(self.environment),
            "poll_seconds": poll_seconds(self.environment),
        });
        emit_success(self.format, self.label, payload, message);
        ExitCode::SUCCESS
    }

    /// Pulls every source that can fast-forward; blocked ones are skipped with a reason.
    fn pull_all(&self) -> ExitCode {
        let pulled: Vec<PullOutcome> = self.checkouts.iter().map(pull).collect();
        let sources: Vec<SourceStatus> = self.checkouts.iter().map(inspect).collect();
        let message = pulled.iter().map(pull_line).collect::<Vec<_>>().join("\n");
        let payload = json!({
            "project": self.environment.spec.project,
            "pulled": pulled,
            "sources": sources,
        });
        emit_success(self.format, self.label, payload, message);
        ExitCode::SUCCESS
    }

    fn update(&self, config_file: &Path, options: &Options) -> ExitCode {
        let report = update(&UpdateRequest {
            config_file,
            checkouts: self.checkouts,
            confirm: options.confirm,
            trusted_hooks: options.trusted_hooks.as_deref(),
        });
        let reason = report.reason.clone().unwrap_or_default();
        if report.result == UpdateResult::Failed {
            return fail(
                self.format,
                self.label,
                Failure::new(EXIT_OPERATION, reason),
            );
        }
        let result = serde_json::to_value(report.result).unwrap_or_default();
        let message = format!("{}{}", result.as_str().unwrap_or("?"), suffix(&reason));
        let mut payload = serde_json::to_value(&report).unwrap_or_default();
        payload["project"] = json!(self.environment.spec.project);
        emit_success(self.format, self.label, payload, message);
        ExitCode::SUCCESS
    }
}

/// Shortest `poll` of all sources: how often the supervisor fetches this stack.
fn poll_seconds(environment: &Environment) -> Option<u64> {
    environment
        .spec
        .sources
        .values()
        .filter_map(|source| source.poll_interval())
        .map(|interval| interval.as_secs())
        .min()
}

fn suffix(reason: &str) -> String {
    if reason.is_empty() {
        String::new()
    } else {
        format!(": {reason}")
    }
}

fn human_line(status: &SourceStatus) -> String {
    let detail = match &status.error {
        Some(error) => format!(" ({error})"),
        None => format!(
            " ↑{} ↓{}{}",
            status.ahead,
            status.behind,
            if status.dirty { " dirty" } else { "" }
        ),
    };
    format!(
        "{}\t{}\t{}{detail}",
        status.name,
        status.branch.as_deref().unwrap_or("-"),
        status.state.as_str(),
    )
}

fn pull_line(outcome: &PullOutcome) -> String {
    let reason = outcome.reason.as_deref().unwrap_or("-");
    match outcome.result {
        PullResult::Pulled => format!(
            "{}\tpulled → {}",
            outcome.name,
            short(outcome.to.as_deref().unwrap_or("?"))
        ),
        PullResult::Skipped => format!("{}\tskipped: {reason}", outcome.name),
        PullResult::Failed => format!("{}\tfailed: {reason}", outcome.name),
    }
}

fn short(sha: &str) -> &str {
    sha.get(..12).unwrap_or(sha)
}

fn fail(format: Format, label: &str, failure: Failure) -> ExitCode {
    emit_failure(format, label, &failure);
    ExitCode::from(failure.code)
}
