//! `vzctl docker default ensure|start|stop|status|maintain|serve` and the
//! `/var/run/docker.sock` link.
use super::host::{vm_id, SupervisorHost};
use super::lifecycle::{Host, Missing, Presence};
use super::maintain::{self, Options};
use super::{activity, autosize, load_settings, ports, serve, status, system_socket};
use crate::docker::cli::{docker_failure, print_envelope_or_human, OutputFormat};
use crate::failure::Failure;
use serde_json::{json, Value};
use std::path::Path;
use std::process::ExitCode;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Verb {
    Ensure,
    Start,
    Stop,
    Status,
    Maintain(Options),
    Serve,
    InstallSocket,
    UninstallSocket,
}

impl Verb {
    /// `args` after `docker default`; only `maintain` takes flags.
    pub(super) fn parse(args: &[&str]) -> Option<Self> {
        match args {
            ["ensure"] => Some(Self::Ensure),
            ["start"] => Some(Self::Start),
            ["stop"] => Some(Self::Stop),
            ["status"] => Some(Self::Status),
            ["serve"] => Some(Self::Serve),
            ["install-socket"] => Some(Self::InstallSocket),
            ["uninstall-socket"] => Some(Self::UninstallSocket),
            ["maintain", flags @ ..] => {
                let mut options = Options::default();
                for flag in flags {
                    match *flag {
                        "--now" => options.force_prune = true,
                        "--dry-run" => options.dry_run = true,
                        _ => return None,
                    }
                }
                Some(Self::Maintain(options))
            }
            _ => None,
        }
    }

    fn name(self) -> &'static str {
        match self {
            Self::Ensure => "ensure",
            Self::Start => "start",
            Self::Stop => "stop",
            Self::Status => "status",
            Self::Maintain(_) => "maintain",
            Self::Serve => "serve",
            Self::InstallSocket => "install-socket",
            Self::UninstallSocket => "uninstall-socket",
        }
    }
}

/// Runs `verb` and prints its envelope or human summary.
pub(super) fn command(verb: Verb, format: OutputFormat, state_dir: &Path) -> ExitCode {
    let command = format!("docker.default.{}", verb.name());
    let host = SupervisorHost::new(state_dir);
    let result = match verb {
        Verb::Ensure => up(&host, state_dir, Missing::Create),
        Verb::Start => up(&host, state_dir, Missing::Fail),
        Verb::Stop => stop(&host),
        Verb::Status => current_status(&host, state_dir),
        Verb::Maintain(options) => load_settings(state_dir)
            .and_then(|settings| maintain::run(state_dir, &settings, options)),
        Verb::Serve => Err(serve::run(state_dir)),
        Verb::InstallSocket => system_socket::install(state_dir),
        Verb::UninstallSocket => system_socket::uninstall(state_dir),
    };
    match result {
        Ok(summary) => print_envelope_or_human(format, &command, 0, summary.clone(), || {
            if verb == Verb::Status {
                status::print_human(&summary);
            } else {
                println!("{}", summary["message"].as_str().unwrap_or_default());
            }
        }),
        Err(failure) => docker_failure(format, &command, failure.code, failure.message),
    }
}

fn up(host: &SupervisorHost, state_dir: &Path, missing: Missing) -> Result<Value, Failure> {
    let (found, steps) = super::bring_up(host, state_dir, missing)?;
    let steps = steps.iter().map(|step| step.as_str()).collect::<Vec<_>>();
    let message = if steps.is_empty() {
        format!("{} is running", vm_id())
    } else {
        format!("{} was {} and is ready", vm_id(), found.as_str())
    };
    Ok(json!({ "message": message, "vmId": vm_id(), "was": found.as_str(), "steps": steps }))
}

/// Graceful stop; a missing or stopped VM is fine as it is.
fn stop(host: &SupervisorHost) -> Result<Value, Failure> {
    let found = host.presence()?;
    if matches!(
        found,
        Presence::Starting | Presence::Running | Presence::Stopping
    ) {
        host.stop()?;
    }
    let message = match found {
        Presence::Missing => format!("{} does not exist", vm_id()),
        Presence::Stopped => format!("{} is already stopped", vm_id()),
        _ => format!("{} stopped", vm_id()),
    };
    Ok(json!({ "message": message, "vmId": vm_id(), "was": found.as_str() }))
}

fn current_status(host: &SupervisorHost, state_dir: &Path) -> Result<Value, Failure> {
    let settings = load_settings(state_dir)?;
    let presence = host.presence()?;
    let manifest = host.manifest();
    Ok(status::document(&status::Inputs {
        presence,
        settings: &settings,
        manifest: manifest.as_ref(),
        activity: &activity::load(state_dir),
        maintenance: &maintain::load(state_dir),
        sizing: &autosize::load(state_dir),
        ports: &ports::load(state_dir),
    }))
}
