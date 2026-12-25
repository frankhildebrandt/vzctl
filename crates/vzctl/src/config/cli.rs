//! `vzctl validate`: argument parsing and output envelopes.
use super::*;
use crate::exit::{EXIT_INVALID_INPUT, EXIT_USAGE};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::process::ExitCode;

const API_VERSION: &str = "vzctl.dev/v1";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Format {
    Human,
    Json,
}

#[derive(Debug, Eq, PartialEq)]
struct Options {
    directory: PathBuf,
    format: Format,
    export_schema: bool,
}

pub(crate) fn command(args: impl Iterator<Item = String>) -> ExitCode {
    let args = args.collect::<Vec<_>>();
    let requested_format = requested_format(&args);
    let options = match parse_options(args.into_iter()) {
        Ok(options) => options,
        Err(message) => {
            emit_usage_failure(requested_format, &message);
            return ExitCode::from(EXIT_USAGE);
        }
    };

    if options.export_schema {
        println!(
            "{}",
            serde_json::to_string_pretty(&json_schema())
                .expect("hypernetwork schema always serializes")
        );
        return ExitCode::SUCCESS;
    }

    let path = config_path(&options.directory);
    let checked = validate_path(&path).and_then(|environment| {
        let issues = unsupported_settings(&environment);
        if issues.is_empty() {
            Ok(environment)
        } else {
            Err(issues)
        }
    });
    match checked {
        Ok(environment) => {
            match options.format {
                Format::Human => println!("valid: {}", path.display()),
                Format::Json => println!(
                    "{}",
                    success_envelope(&path, &environment.metadata.name, &environment.spec.project)
                ),
            }
            ExitCode::SUCCESS
        }
        Err(issues) => {
            emit_validation_failure(options.format, &path, &issues);
            ExitCode::from(EXIT_INVALID_INPUT)
        }
    }
}

fn parse_options(mut args: impl Iterator<Item = String>) -> Result<Options, String> {
    let mut directory = PathBuf::from(".");
    let mut format = Format::Human;
    let mut export_schema = false;
    while let Some(argument) = args.next() {
        match argument.as_str() {
            "-C" => {
                let value = args
                    .next()
                    .filter(|value| !value.is_empty())
                    .ok_or_else(|| "-C requires a directory or config path".to_string())?;
                directory = PathBuf::from(value);
            }
            "--format" => {
                format = match args.next().as_deref() {
                    Some("human") => Format::Human,
                    Some("json") => Format::Json,
                    Some(value) => return Err(format!("unsupported validate format: {value}")),
                    None => return Err("--format requires human or json".to_string()),
                };
            }
            "--schema" => export_schema = true,
            "-h" | "--help" => return Err(usage().to_string()),
            _ => return Err(format!("unknown validate option: {argument}")),
        }
    }
    if export_schema && directory != Path::new(".") {
        return Err("--schema cannot be combined with -C".to_string());
    }
    if export_schema && format != Format::Human {
        return Err("--schema cannot be combined with --format".to_string());
    }
    Ok(Options {
        directory,
        format,
        export_schema,
    })
}

fn requested_format(args: &[String]) -> Format {
    args.windows(2)
        .find(|pair| pair[0] == "--format" && pair[1] == "json")
        .map(|_| Format::Json)
        .unwrap_or(Format::Human)
}

fn success_envelope(path: &Path, name: &str, project: &str) -> Value {
    json!({
        "apiVersion": API_VERSION,
        "command": "validate",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": "hypernetwork/v1 config is valid",
            "errors": 0,
        },
        "config": {
            "path": path,
            "apiVersion": "hypernetwork/v1",
            "name": name,
            "project": project,
        },
        "errors": [],
    })
}

fn emit_usage_failure(format: Format, message: &str) {
    match format {
        Format::Human => eprintln!("{message}"),
        Format::Json => println!(
            "{}",
            failure_envelope(
                EXIT_USAGE,
                "invalid validate command",
                &[ValidationIssue::new("$", message, "usage")]
            )
        ),
    }
}

fn emit_validation_failure(format: Format, path: &Path, issues: &[ValidationIssue]) {
    match format {
        Format::Human => {
            eprintln!("invalid: {}", path.display());
            for issue in issues {
                eprintln!("  {}: {}", issue.path, issue.message);
            }
        }
        Format::Json => println!(
            "{}",
            failure_envelope(
                EXIT_INVALID_INPUT,
                &format!(
                    "hypernetwork/v1 config has {} validation error(s)",
                    issues.len()
                ),
                issues
            )
        ),
    }
}

fn failure_envelope(exit_code: u8, message: &str, issues: &[ValidationIssue]) -> Value {
    json!({
        "apiVersion": API_VERSION,
        "command": "validate",
        "status": "fail",
        "exit_code": exit_code,
        "summary": {
            "message": message,
            "errors": issues.len(),
        },
        "errors": issues,
    })
}

fn usage() -> &'static str {
    "usage: vzctl validate [-C <directory|config>] [--format human|json]\n       vzctl validate --schema"
}
