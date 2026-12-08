//! `vzctl stack container|compose add|remove`: Docker workloads of a
//! docker-role VM in `hypernetwork.config.yaml`.
use super::{
    emit_failure, emit_success, emit_validation_failure, next_value, parse_format_arg,
    CommonOptions, Format,
};
use crate::config::{
    add_compose_file, add_container, config_path, remove_compose_file, remove_container,
    update_environment_file, ComposeBuild, ComposeFile, ComposeFileOptions, ContainerBuild,
    ContainerConfig, Environment, ValidationIssue,
};
use crate::exit::{EXIT_INVALID_INPUT, EXIT_USAGE};
use crate::failure::Failure;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::process::ExitCode;

pub(super) fn container_command(args: &[String], requested_format: Format) -> ExitCode {
    match args.first().map(String::as_str) {
        Some("add") => run(
            &args[1..],
            requested_format,
            "stack.container.add",
            parse_container_add,
        ),
        Some("remove") => run(
            &args[1..],
            requested_format,
            "stack.container.remove",
            parse_container_remove,
        ),
        _ => usage_failure(requested_format, "stack.container", args, container_usage()),
    }
}

pub(super) fn compose_command(args: &[String], requested_format: Format) -> ExitCode {
    match args.first().map(String::as_str) {
        Some("add") => run(
            &args[1..],
            requested_format,
            "stack.compose.add",
            parse_compose_add,
        ),
        Some("remove") => run(
            &args[1..],
            requested_format,
            "stack.compose.remove",
            parse_compose_remove,
        ),
        _ => usage_failure(requested_format, "stack.compose", args, compose_usage()),
    }
}

pub(super) fn container_usage() -> &'static str {
    "usage: vzctl stack container add <vm> <name> (--image IMG | --build CTX [--dockerfile F] [--build-arg K=V]… [--target T]) [-p SPEC]… [-e K=V]… [-v SPEC]… [--restart POLICY] [-C path] [--format human|json]\n       vzctl stack container remove <vm> <name> [-C path] [--format human|json]"
}

pub(super) fn compose_usage() -> &'static str {
    "usage: vzctl stack compose add <vm> <file> [--profile P]… [--env-file F]… [--build missing|always|never] [-C path] [--format human|json]\n       vzctl stack compose remove <vm> <file> [-C path] [--format human|json]"
}

/// A config change applied under the writer's lock.
type Apply = Box<dyn FnOnce(&mut Environment) -> Result<(), Vec<ValidationIssue>>>;

/// One parsed workload mutation: the config change and how to report it.
struct Mutation {
    common: CommonOptions,
    apply: Apply,
    payload: Value,
    message: String,
}

type Parser = fn(&[String]) -> Result<Mutation, Failure>;

/// Parse, mutate the config under its lock, and report as `command`.
fn run(args: &[String], requested_format: Format, command: &str, parse: Parser) -> ExitCode {
    let mutation = match parse(args) {
        Ok(mutation) => mutation,
        Err(failure) => {
            emit_failure(requested_format, command, &failure);
            return ExitCode::from(failure.code);
        }
    };
    let format = mutation.common.format;
    let config_file = config_path(&mutation.common.config);
    match update_environment_file(&config_file, mutation.apply) {
        Ok(_) => {
            let mut payload = mutation.payload;
            payload["path"] = json!(config_file);
            emit_success(
                format,
                command,
                payload,
                format!("{} in {}", mutation.message, config_file.display()),
            );
            ExitCode::SUCCESS
        }
        Err(issues) => {
            emit_validation_failure(format, command, &config_file, &issues);
            ExitCode::from(EXIT_INVALID_INPUT)
        }
    }
}

fn usage_failure(format: Format, command: &str, args: &[String], usage: &str) -> ExitCode {
    let message = match args.first() {
        Some(other) => format!("unknown {} subcommand: {other}", command.replace('.', " ")),
        None => usage.to_string(),
    };
    emit_failure(format, command, &Failure::new(EXIT_USAGE, message));
    ExitCode::from(EXIT_USAGE)
}

/// Shared argument scan: `-C`, `--format`, two positionals and the flags a
/// verb accepts (`flag` returns whether it consumed the option).
struct Scan {
    common: CommonOptions,
    positionals: Vec<String>,
}

fn scan(
    args: &[String],
    label: &str,
    mut flag: impl FnMut(&str, &mut dyn FnMut() -> Result<String, Failure>) -> Result<bool, Failure>,
) -> Result<Scan, Failure> {
    let mut common = CommonOptions::default();
    let mut positionals = Vec::new();
    let mut index = 0;
    while index < args.len() {
        let argument = args[index].as_str();
        index += 1;
        let mut value = || {
            let value = next_value(args, index, &format!("{argument} requires a value"));
            index += 1;
            value
        };
        match argument {
            "--" => {
                positionals.extend_from_slice(&args[index..]);
                break;
            }
            "-C" | "--config" => common.config = value()?.into(),
            "--format" => {
                let raw = value()?;
                common.format = parse_format_arg(Some(&raw))?;
            }
            option if option.starts_with('-') => {
                if !flag(option, &mut value)? {
                    return Err(Failure::new(
                        EXIT_USAGE,
                        format!("unknown {label} option: {option}"),
                    ));
                }
            }
            positional => positionals.push(positional.to_string()),
        }
    }
    if positionals.len() != 2 {
        return Err(Failure::new(
            EXIT_USAGE,
            format!("{label} requires exactly <vm> and one name or file"),
        ));
    }
    Ok(Scan {
        common,
        positionals,
    })
}

fn parse_container_add(args: &[String]) -> Result<Mutation, Failure> {
    let label = "stack container add";
    let mut image = None;
    let mut build: Option<ContainerBuild> = None;
    let mut dockerfile = None;
    let mut target = None;
    let mut build_args = BTreeMap::new();
    let mut ports = Vec::new();
    let mut env = BTreeMap::new();
    let mut volumes = Vec::new();
    let mut restart = None;
    let scan = scan(args, label, |option, value| {
        match option {
            "--image" => image = Some(value()?),
            "--build" => {
                build = Some(ContainerBuild {
                    context: value()?,
                    dockerfile: None,
                    args: BTreeMap::new(),
                    target: None,
                })
            }
            "--dockerfile" => dockerfile = Some(value()?),
            "--target" => target = Some(value()?),
            "--build-arg" => insert_pair(&mut build_args, &value()?, option)?,
            "-p" | "--port" => ports.push(value()?),
            "-e" | "--env" => insert_pair(&mut env, &value()?, option)?,
            "-v" | "--volume" => volumes.push(value()?),
            "--restart" => restart = Some(value()?),
            _ => return Ok(false),
        }
        Ok(true)
    })?;
    let build = match build {
        Some(build) => Some(ContainerBuild {
            dockerfile,
            args: build_args,
            target,
            ..build
        }),
        None if dockerfile.is_some() || target.is_some() || !build_args.is_empty() => {
            return Err(Failure::new(
                EXIT_USAGE,
                "--dockerfile, --target and --build-arg require --build",
            ));
        }
        None => None,
    };
    if image.is_some() == build.is_some() {
        return Err(Failure::new(
            EXIT_USAGE,
            format!("{label} requires exactly one of --image or --build"),
        ));
    }
    let [vm, name] = <[String; 2]>::try_from(scan.positionals).expect("scan checks two");
    let container = ContainerConfig {
        image,
        build,
        ports,
        env,
        volumes,
        restart,
        command: Vec::new(),
        workdir: None,
        user: None,
    };
    Ok(Mutation {
        common: scan.common,
        payload: json!({"vm": vm, "container": name, "spec": container}),
        message: format!("added container {name} to VM {vm}"),
        apply: Box::new(move |environment| add_container(environment, &vm, &name, container)),
    })
}

fn parse_container_remove(args: &[String]) -> Result<Mutation, Failure> {
    let scan = scan(args, "stack container remove", |_, _| Ok(false))?;
    let [vm, name] = <[String; 2]>::try_from(scan.positionals).expect("scan checks two");
    Ok(Mutation {
        common: scan.common,
        payload: json!({"vm": vm, "container": name}),
        message: format!("removed container {name} from VM {vm}"),
        apply: Box::new(move |environment| remove_container(environment, &vm, &name)),
    })
}

fn parse_compose_add(args: &[String]) -> Result<Mutation, Failure> {
    let mut profiles = Vec::new();
    let mut env_files = Vec::new();
    let mut build = ComposeBuild::default();
    let scan = scan(args, "stack compose add", |option, value| {
        match option {
            "--profile" => profiles.push(value()?),
            "--env-file" => env_files.push(value()?),
            "--build" => build = parse_compose_build(&value()?)?,
            _ => return Ok(false),
        }
        Ok(true)
    })?;
    let [vm, file] = <[String; 2]>::try_from(scan.positionals).expect("scan checks two");
    let compose = if profiles.is_empty() && env_files.is_empty() && build == ComposeBuild::default()
    {
        ComposeFile::Path(file.clone())
    } else {
        ComposeFile::Options(ComposeFileOptions {
            file: file.clone(),
            profiles,
            env_files,
            build,
        })
    };
    Ok(Mutation {
        common: scan.common,
        payload: json!({"vm": vm, "composeFile": compose}),
        message: format!("added compose file {file} to VM {vm}"),
        apply: Box::new(move |environment| add_compose_file(environment, &vm, compose)),
    })
}

fn parse_compose_remove(args: &[String]) -> Result<Mutation, Failure> {
    let scan = scan(args, "stack compose remove", |_, _| Ok(false))?;
    let [vm, file] = <[String; 2]>::try_from(scan.positionals).expect("scan checks two");
    Ok(Mutation {
        common: scan.common,
        payload: json!({"vm": vm, "composeFile": file}),
        message: format!("removed compose file {file} from VM {vm}"),
        apply: Box::new(move |environment| remove_compose_file(environment, &vm, &file)),
    })
}

fn parse_compose_build(raw: &str) -> Result<ComposeBuild, Failure> {
    serde_json::from_value(json!(raw))
        .map_err(|_| Failure::new(EXIT_USAGE, "--build requires missing, always or never"))
}

fn insert_pair(map: &mut BTreeMap<String, String>, raw: &str, option: &str) -> Result<(), Failure> {
    match raw.split_once('=') {
        Some((key, value)) if !key.is_empty() => {
            map.insert(key.to_string(), value.to_string());
            Ok(())
        }
        _ => Err(Failure::new(
            EXIT_USAGE,
            format!("{option} requires KEY=VALUE"),
        )),
    }
}
