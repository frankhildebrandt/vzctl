//! `vzctl docker default …`: lifecycle verbs and `config show|set|unset|replace`.
use super::lifecycle_cli::{self, Verb};
use super::settings::Settings;
use super::store::{self, StoreError};
use crate::docker::cli::{docker_failure, print_envelope_or_human, OutputFormat};
use crate::exit::{EXIT_INVALID_INPUT, EXIT_OPERATION, EXIT_USAGE};
use serde_json::json;
use std::io::Read;
use std::path::Path;
use std::process::ExitCode;

const USAGE: &str = "usage: vzctl docker default ensure|start|stop|status|maintain [--now] [--dry-run] [--format human|json]\n\
\x20      vzctl docker default install-socket|uninstall-socket [--format human|json]\n\
\x20      vzctl docker default config show|set <key> <value>|unset <key>|replace --stdin [--format human|json]";

/// Runs `args` (everything after `docker default`).
pub(in crate::docker) fn command(
    args: &[String],
    format: OutputFormat,
    state_dir: &Path,
) -> ExitCode {
    let args = args.iter().map(String::as_str).collect::<Vec<_>>();
    if let Some(verb) = Verb::parse(&args) {
        return lifecycle_cli::command(verb, format, state_dir);
    }
    let (verb, result) = match args.as_slice() {
        ["config", "show"] => ("show", store::load(state_dir)),
        ["config", "set", key, value] => ("set", store::set(state_dir, key, value).map(saved)),
        ["config", "unset", key] => ("unset", store::unset(state_dir, key).map(saved)),
        ["config", "replace", "--stdin"] => (
            "replace",
            read_stdin()
                .and_then(|source| store::replace(state_dir, &source))
                .map(saved),
        ),
        _ => {
            eprintln!("{USAGE}");
            return docker_failure(
                format,
                "docker.default",
                EXIT_USAGE,
                "unknown docker default command".into(),
            );
        }
    };
    let command = format!("docker.default.config.{verb}");
    match result {
        Ok((settings, exists)) => report(format, &command, state_dir, &settings, exists),
        Err(StoreError::Invalid(issues)) => invalid(format, &command, issues),
        Err(StoreError::Io(message)) => docker_failure(format, &command, EXIT_OPERATION, message),
    }
}

/// After a successful write the file exists.
fn saved(settings: Settings) -> (Settings, bool) {
    (settings, true)
}

fn read_stdin() -> Result<String, StoreError> {
    let mut source = String::new();
    std::io::stdin()
        .read_to_string(&mut source)
        .map_err(|error| StoreError::Io(format!("cannot read stdin: {error}")))?;
    Ok(source)
}

/// Prints the effective settings and the `overrides` set in the file;
/// editors write back only the overrides, so defaults stay unpinned.
fn report(
    format: OutputFormat,
    command: &str,
    state_dir: &Path,
    settings: &Settings,
    exists: bool,
) -> ExitCode {
    let path = store::path(state_dir);
    let settings = settings.to_json();
    let overrides = store::overrides(state_dir).unwrap_or_else(|_| json!({}));
    let summary = json!({
        "path": path, "exists": exists, "settings": settings, "overrides": overrides,
    });
    print_envelope_or_human(format, command, 0, summary, || {
        let origin = if exists {
            ""
        } else {
            " (not present: defaults)"
        };
        println!("# {}{origin}", path.display());
        print!("{}", serde_yaml::to_string(&settings).unwrap_or_default());
    })
}

fn invalid(format: OutputFormat, command: &str, issues: Vec<String>) -> ExitCode {
    for issue in &issues {
        eprintln!("{issue}");
    }
    let message = format!(
        "invalid default Docker settings; nothing written: {}",
        issues.join("; ")
    );
    let summary = json!({ "message": message, "issues": issues });
    print_envelope_or_human(format, command, EXIT_INVALID_INPUT, summary, || {})
}
