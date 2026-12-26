//! Plan a new, independent stack. Only publication may write to disk. Never
//! pass a source document, validation message or RPC payload to the reporter.
mod inventory;
mod paths;
mod rewrite;

use super::{emit_failure, emit_success, emit_validation_failure, parse_format_arg, Format};
use crate::config::{self, Environment, ValidationIssue, CONFIG_FILE};
use crate::exit::{EXIT_INVALID_INPUT, EXIT_USAGE};
use crate::failure::Failure;
use serde::Serialize;
use serde_json::json;
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

const COMMAND: &str = "stack.fork";

struct Options {
    source: PathBuf,
    output: PathBuf,
    name: String,
    dry_run: bool,
    volumes: BTreeMap<String, String>,
}

fn parse(args: &[String]) -> Result<Options, Failure> {
    let usage = |message| Failure::new(EXIT_USAGE, message);
    let mut args = args.iter();
    let mut source = None;
    let mut output = None;
    let mut name = None;
    let mut volumes = BTreeMap::new();
    let mut dry_run = false;
    let mut format = None;
    while let Some(flag) = args.next() {
        let mut value = |message| {
            args.next()
                .filter(|s| !s.is_empty() && !s.starts_with('-'))
                .ok_or_else(|| usage(message))
        };
        match flag.as_str() {
            "-C" | "--config" if source.is_none() => {
                source = Some(PathBuf::from(value("-C requires a path")?));
            }
            "--name" if name.is_none() => name = Some(value("--name requires a project")?.clone()),
            "--output" if output.is_none() => {
                output = Some(PathBuf::from(value("--output requires a directory")?));
            }
            "--dry-run" if !dry_run => dry_run = true,
            "--volume" => {
                let message = "--volume requires NAME=PATH";
                let (key, path) = value(message)?
                    .split_once('=')
                    .filter(|(key, path)| config::valid_volume_name(key) && !path.is_empty())
                    .ok_or_else(|| usage(message))?;
                if volumes.insert(key.to_owned(), path.to_owned()).is_some() {
                    return Err(usage("set --volume only once for each name"));
                }
            }
            "--format" if format.is_none() => format = Some(parse_format_arg(args.next())?),
            _ => {
                return Err(usage(
                    "unknown or repeated stack fork option; see vzctl stack fork --help",
                ))
            }
        }
    }
    Ok(Options {
        source: config::config_path(&source.unwrap_or_else(|| PathBuf::from("."))),
        name: name.ok_or_else(|| usage("--name is required"))?,
        output: output.ok_or_else(|| usage("--output is required"))?,
        dry_run,
        volumes,
    })
}

pub(super) fn command(args: &[String], format: Format, socket: &Path) -> ExitCode {
    if crate::help::handled(args, "stack") {
        return ExitCode::SUCCESS;
    }
    let options = match parse(args) {
        Ok(options) => options,
        Err(failure) => {
            emit_failure(format, COMMAND, &failure);
            return ExitCode::from(failure.code);
        }
    };
    match run(&options, socket) {
        Ok(plan) => {
            plan.report(format, options.dry_run);
            ExitCode::SUCCESS
        }
        Err(Error::Input(issue)) => {
            emit_validation_failure(format, COMMAND, &options.source, &[issue]);
            ExitCode::from(EXIT_INVALID_INPUT)
        }
        Err(Error::Runtime(failure)) => {
            emit_failure(format, COMMAND, &failure);
            ExitCode::from(failure.code)
        }
    }
}

#[derive(Debug)]
enum Error {
    Input(ValidationIssue),
    Runtime(Failure),
}

type Checked<T> = Result<T, Error>;

fn invalid(path: impl Into<String>, message: impl Into<String>) -> Error {
    Error::Input(ValidationIssue::new(path, message, "semantic"))
}

// Schema errors can quote entire objects, including inline credentials.
fn validation_error(issues: Vec<ValidationIssue>, context: &str) -> Error {
    let issue = &issues[0];
    let detail = match issue.kind {
        "syntax" => "invalid YAML",
        "schema" => "invalid hypernetwork/v1 field",
        "io" => "cannot access the configuration file",
        _ if issue.path.contains(".ports[") => "invalid or duplicate host port or unknown VM",
        _ if issue.path.contains(".volumes.") => {
            "check that the directory exists and is allowed on this Mac"
        }
        _ => "invalid or unsupported setting or reference",
    };
    invalid(&issue.path, format!("{context}: {detail}"))
}

#[derive(Serialize, PartialEq)]
struct Change {
    path: String,
    from: String,
    to: String,
}

struct Plan {
    yaml: String,
    destination: PathBuf,
    environment: Environment,
    changes: Vec<Change>,
    notes: Vec<String>,
    registry_checked: bool,
}

impl Plan {
    fn report(self, format: Format, dry_run: bool) {
        let action = if dry_run { "preview" } else { "created" };
        let mut message = format!("{action}: {}", self.destination.display());
        if format == Format::Human {
            for change in &self.changes {
                message.push_str(&format!(
                    "\n  {}: {} -> {}",
                    change.path, change.from, change.to
                ));
            }
            for note in &self.notes {
                message.push_str(&format!("\n  {note}"));
            }
            message.push_str("\nNo registration or apply.");
        }
        emit_success(
            format,
            COMMAND,
            json!({
                "path": self.destination, "dry_run": dry_run,
                "project": self.environment.spec.project, "domain": self.environment.spec.domain,
                "registry_checked": self.registry_checked, "changes": self.changes, "notes": self.notes,
            }),
            message,
        );
    }
}

fn run(options: &Options, socket: &Path) -> Checked<Plan> {
    let plan = build_plan(options, socket)?;
    if options.dry_run {
        return Ok(plan);
    }
    // Two forks with different target names can pick the very same ports.
    // Serialize the last inventory check and publication among siblings,
    // without leaving another lockfile or ever locking during preview.
    let output = plan.destination.parent().unwrap();
    let directory = output
        .ancestors()
        .skip(1)
        .find(|p| p.is_dir())
        .ok_or_else(|| invalid("--output", "cannot find parent directory"))?;
    let guard = fs::File::open(directory)
        .map_err(|_| invalid("--output", "cannot open parent directory"))?;
    guard.try_lock().map_err(|_| {
        invalid(
            "--output",
            "cannot lock parent directory for fork; retry when other writers finish",
        )
    })?;
    let verified = build_plan(options, socket)?;
    if verified.destination != plan.destination
        || verified.changes != plan.changes
        || verified.notes != plan.notes
        || verified.registry_checked != plan.registry_checked
        || verified.yaml != plan.yaml
    {
        return Err(invalid(
            "$",
            "source or allocations changed; repeat stack fork --dry-run",
        ));
    }
    fs::create_dir_all(output)
        .map_err(|_| invalid("--output", "cannot create the target directory"))?;
    config::write_environment_atomic(&plan.destination, &plan.environment, false)
        .map_err(|issues| validation_error(issues, "cannot publish target"))?
        .ok_or_else(target_exists)?;
    Ok(plan)
}

fn target_exists() -> Error {
    invalid(
        "--output",
        "target hypernetwork.config.yaml already exists; choose a different directory",
    )
}

fn build_plan(options: &Options, socket: &Path) -> Checked<Plan> {
    if !crate::certs::valid_cert_hostname(&options.name)
        || options.name.contains('.')
        || crate::docker::default_vm::is_default_project(&options.name)
    {
        return Err(invalid(
            "$.spec.project",
            "choose a lowercase DNS label other than default for --name",
        ));
    }
    let source_dir = config::config_dir(&options.source)
        .canonicalize()
        .map_err(|_| invalid("-C", "cannot resolve source directory"))?;
    let output = paths::output_dir(&options.output)?;
    let destination = output.join(CONFIG_FILE);
    if paths::exists(&destination)? {
        return Err(target_exists());
    }
    paths::check_writer_lock(&config::lock_path(&destination))?;
    let source = fs::read_to_string(&options.source)
        .map_err(|_| invalid("-C", "cannot read source hypernetwork.config.yaml"))?;
    paths::check_inline_credentials(&source)?;
    let mut environment = config::validate_source_with_base(&source, Some(&source_dir))
        .map_err(|issues| validation_error(issues, "source"))?;
    let unsupported = config::unsupported_settings(&environment);
    if !unsupported.is_empty() {
        return Err(validation_error(unsupported, "source"));
    }
    let mut notes = Vec::new();
    paths::placement(&options.name, &mut notes)?;
    let mut inventory =
        inventory::Inventory::read(&environment, &source_dir, &output, socket, options)?;
    if !inventory.registry_checked {
        notes.push(
            "No supervisor registry in this state directory. Checked local allocations only."
                .into(),
        );
    }
    paths::prepare(
        &mut environment.spec,
        &source_dir,
        &output,
        &inventory.protected,
        &options.volumes,
        &mut notes,
    )?;
    let changes = rewrite::apply(&mut environment, &options.name, &mut inventory)?;
    let yaml = config::serialize_environment_yaml(&environment);
    config::validate_source_with_base(&yaml, Some(&output))
        .map_err(|issues| validation_error(issues, "target"))?;
    Ok(Plan {
        yaml,
        destination,
        environment,
        changes,
        notes,
        registry_checked: inventory.registry_checked,
    })
}
