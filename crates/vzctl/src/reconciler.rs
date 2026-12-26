// Apply orchestration; domain operations live in the modules below.
mod adopt;
mod ca_preflight;
mod containers;
mod creation;
mod deadline;
mod guest;
mod hosts;
mod inputs;
mod io;
mod journal;
mod lease;
mod mounts;
mod network;
mod plan;
mod purge;
mod services;
mod vm;
mod workloads;

pub(crate) use adopt::discover_vm_manifests;
use adopt::*;
use ca_preflight::*;
use containers::*;
use creation::*;
use guest::*;
use hosts::*;
use inputs::*;
use io::*;
use journal::*;
use lease::*;
use mounts::*;
use network::*;
pub(crate) use plan::stack_id;
use plan::*;
use purge::PurgePlan;
use services::*;
use vm::*;
use workloads::*;

use crate::config::{self, Environment, VmConfig};
use crate::exit::{
    EXIT_INCOMPLETE_JOURNAL, EXIT_INVALID_INPUT, EXIT_LEASE_HELD, EXIT_OPERATION, EXIT_SUPERVISOR,
    EXIT_USAGE,
};
use crate::failure::Failure;
use crate::progress::{
    self, parse_progress_flag, resolve_progress_mode, ProgressMessage, ProgressMode,
    ProgressReporter, APPLY_STEPS, DOWN_STEPS,
};
use crate::stack::lock;
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, OpenOptions};
use std::io::{BufRead, BufReader, IsTerminal, Read, Write};
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const API_VERSION: &str = "vzctl.dev/v1";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Format {
    Human,
    Json,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Mode {
    Plan,
    Diff,
    Up,
    Apply,
    Down,
    Adopt,
}

impl Mode {
    fn command(self) -> &'static str {
        match self {
            Self::Plan => "plan",
            Self::Diff => "diff",
            Self::Up => "up",
            Self::Apply => "apply",
            Self::Down => "down",
            Self::Adopt => "adopt",
        }
    }
}

#[derive(Clone, Debug)]
struct Options {
    mode: Mode,
    config: PathBuf,
    format: Format,
    locked: bool,
    force: bool,
    resume: bool,
    abort: bool,
    /// Journal previously reviewed by the caller of --resume or --abort.
    journal_id: Option<String>,
    /// Recorded as the aborted journal's error (`apply --abort --reason`).
    abort_reason: Option<String>,
    purge: bool,
    dry_run: bool,
    plan_id: Option<String>,
    progress: ProgressMode,
}

impl Options {
    fn fail(&self, mut failure: Failure) -> ExitCode {
        if self.plan_id.is_some()
            && failure.code == EXIT_INVALID_INPUT
            && !failure.message.contains("--dry-run")
        {
            failure
                .message
                .push_str(". Review a new preview with `vzctl down --purge --dry-run`");
        }
        emit_failure(self.format, self.mode.command(), &failure);
        ExitCode::from(failure.code)
    }
}

/// Confirmation, progress and execution must refer to the same inspected journal.
struct StackSnapshot {
    stack_id: String,
    state: Value,
    pins: Option<lock::Verified>,
    mode: Mode,
    purge: bool,
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
struct Resource {
    kind: String,
    name: String,
    labels: BTreeMap<String, String>,
    state: String,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
struct PlanAction {
    action: &'static str,
    kind: String,
    name: String,
    breaking: bool,
    reason: String,
}

#[derive(Debug)]
struct Plan {
    pins: Option<lock::Verified>,
    actions: Vec<PlanAction>,
    desired: Vec<Resource>,
    /// State recorded by the last successful run.
    actual: Vec<Resource>,
}

pub(crate) fn command(
    mode: &str,
    args: impl Iterator<Item = String>,
    socket_path: &Path,
) -> ExitCode {
    let args = args.collect::<Vec<_>>();
    let requested_format = requested_format(&args);
    let options = match parse(mode, args.into_iter()) {
        Ok(options) => options,
        Err(failure) => {
            emit_failure(requested_format, mode, &failure);
            return ExitCode::from(failure.code);
        }
    };
    let snapshot = match inspect_stack(&options, socket_path) {
        Ok(snapshot) => snapshot,
        Err(failure) => return options.fail(failure),
    };
    let purge_warning = options.resume
        && snapshot.mode == Mode::Down
        && snapshot.purge
        && options.format == Format::Human
        && options.progress != ProgressMode::Off;
    if purge_warning {
        eprintln!("{RESUME_PURGE_WARNING}");
    }
    let wants_ui = options.progress == ProgressMode::Ui;
    let asks_first =
        wants_ui && progress::ui_available() && needs_confirmation(&options, &snapshot);
    if wants_ui && progress::ui_available() && !asks_first {
        return run_with_ui(&options, socket_path, snapshot, purge_warning);
    }
    let progress_mode = if wants_ui {
        eprintln!(
            "{}; using plain output",
            if asks_first {
                "breaking changes need confirmation"
            } else {
                "progress dashboard requires an interactive terminal"
            }
        );
        ProgressMode::Plain
    } else {
        options.progress
    };
    let steps = steps_for(snapshot.mode);
    let mut reporter = ProgressReporter::new(progress_mode, None, steps);
    let _listener = if reporter.enabled() {
        Some(progress::spawn_event_listener(
            socket_path,
            None,
            Some(reporter.percent_handle()),
        ))
    } else {
        None
    };
    match run(&options, socket_path, &mut reporter, snapshot) {
        Ok(output) => {
            emit_success(&options, &output);
            ExitCode::SUCCESS
        }
        Err(failure) => options.fail(failure),
    }
}

fn run_with_ui(
    options: &Options,
    socket_path: &Path,
    snapshot: StackSnapshot,
    purge_warning: bool,
) -> ExitCode {
    let (tx, rx) = mpsc::channel();
    let (result_tx, result_rx) = mpsc::channel();
    let _listener = progress::spawn_event_listener(socket_path, Some(tx.clone()), None);
    let steps = steps_for(snapshot.mode);
    let title = if purge_warning {
        format!(
            "down --purge (resume) — deletes VMs and disks — {}",
            options.config.display()
        )
    } else {
        format!("{} {}", options.mode.command(), options.config.display())
    };
    let apply_options = options.clone();
    let apply_socket = socket_path.to_path_buf();
    let ui_result = progress::run_ui_session(&title, rx, move || {
        let mut reporter = ProgressReporter::new(ProgressMode::Ui, Some(tx), steps);
        let result = run(&apply_options, &apply_socket, &mut reporter, snapshot);
        let display = result
            .as_ref()
            .map(|_| ())
            .map_err(|failure| failure.message.clone());
        let _ = result_tx.send(result);
        display
    });
    // The dashboard also returns worker errors as display text. Preserve the
    // original CLI exit code (e.g. 5 for a stale journal) when available.
    let failure = match (ui_result, result_rx.try_recv()) {
        (_, Ok(Err(failure))) => failure,
        (Err(message), _) => Failure::new(EXIT_OPERATION, message),
        (Ok(()), Ok(Ok(output))) => {
            emit_success(options, &output);
            return ExitCode::SUCCESS;
        }
        (Ok(()), Err(_)) => Failure::new(EXIT_OPERATION, "apply worker stopped"),
    };
    options.fail(failure)
}

/// Whether `run` will ask before breaking changes. The dashboard owns the
/// keyboard, so the question only works in plain output. Errors are left for
/// `run` to report.
fn needs_confirmation(options: &Options, snapshot: &StackSnapshot) -> bool {
    if options.force || options.abort {
        return false;
    }
    let plan = || -> Result<Plan, Failure> {
        let actual = actual_resources(&snapshot.state)?;
        let desired = desired_state(options, snapshot.mode, &actual, None)?;
        Ok(build_plan(snapshot.mode, desired.resources, actual))
    };
    plan().is_ok_and(|plan| plan.actions.iter().any(|action| action.breaking))
}

fn inspect_stack(options: &Options, socket_path: &Path) -> Result<StackSnapshot, Failure> {
    let config = load_config(&options.config)?;
    let pins = options
        .locked
        .then(|| lock::check(&options.config, &config))
        .transpose()?;
    // A resume first needs the journal's actual mode, which may be down.
    // Otherwise report unusable settings even with the supervisor offline.
    if !options.abort && !options.resume {
        require_supported(&config, options.mode)?;
    }
    let stack_id = stack_id(&config);
    let state = if options.abort && options.journal_id.is_none() {
        // An unpinned abort is a single atomic RPC with no preceding lookup.
        Value::Null
    } else {
        rpc(socket_path, "stack.inspect", json!({"stack_id": stack_id}))?
    };
    if let Some(expected) = &options.journal_id {
        if state["journal"]["id"].as_str() != Some(expected) {
            return Err(Failure::new(
                EXIT_INCOMPLETE_JOURNAL,
                "journal changed or closed. Inspect the current journal with `vzctl plan`",
            ));
        }
    }
    let (mode, purge) = if options.resume {
        journal_context(&state)?
    } else {
        (options.mode, options.purge)
    };
    Ok(StackSnapshot {
        stack_id,
        state,
        pins,
        mode,
        purge,
    })
}

/// Lets breaking actions pass only with `--force` or an explicit confirmation.
fn authorize_breaking(
    force: bool,
    actions: &[PlanAction],
    confirm: impl FnOnce(&[PlanAction]) -> Result<bool, Failure>,
) -> Result<(), Failure> {
    if force || !actions.iter().any(|action| action.breaking) || confirm(actions)? {
        return Ok(());
    }
    let refused = actions
        .iter()
        .filter(|action| action.breaking)
        .map(|action| {
            format!(
                "\n  {} {} {}: {}",
                action.action, action.kind, action.name, action.reason
            )
        })
        .collect::<String>();
    Err(Failure::new(
        EXIT_INVALID_INPUT,
        format!("breaking changes require confirmation or --force:{refused}"),
    ))
}

fn run(
    options: &Options,
    socket_path: &Path,
    progress: &mut ProgressReporter,
    snapshot: StackSnapshot,
) -> Result<Value, Failure> {
    let StackSnapshot {
        stack_id,
        state,
        pins,
        mode: effective_mode,
        purge: effective_purge,
    } = snapshot;

    if options.abort {
        let mut params =
            json!({"stack_id": stack_id, "holder": holder(), "reason": options.abort_reason});
        // A precondition sent to the legacy method could be silently ignored.
        let method = if let Some(expected) = &options.journal_id {
            params["expected_journal_id"] = json!(expected);
            "stack.journal.abort"
        } else {
            "stack.abort"
        };
        let journal = rpc(socket_path, method, params)?;
        if let Some(expected) = &options.journal_id {
            if journal["id"].as_str() != Some(expected) {
                return Err(Failure::new(
                    EXIT_INCOMPLETE_JOURNAL,
                    "supervisor reported a different journal after abort. Inspect the current journal with `vzctl plan`",
                ));
            }
        }
        return Ok(json!({
            "message": "incomplete apply aborted; drift remains visible",
            "stack_id": stack_id,
            "journal": journal,
            "actions": [],
            "changed": false,
        }));
    }

    let actual = actual_resources(&state)?;
    let target = desired_state(options, effective_mode, &actual, pins.as_ref())?;
    if self::stack_id(&target.environment) != stack_id {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            "stack identity changed while inspecting the configuration; review the stack and retry",
        ));
    }
    if options.resume {
        check_locked_resume(&state, &target.digest, options.locked)?;
    }
    let purge = if effective_mode == Mode::Down && effective_purge {
        let purge = PurgePlan::read(options, &target, &actual, socket_path)?;
        if options.dry_run {
            return Ok(purge.report(&stack_id, true));
        }
        purge.require(options.plan_id.as_deref())?;
        if options.resume {
            purge.check_journal(&state["journal"])?;
        }
        Some(purge)
    } else {
        None
    };
    let Desired {
        environment,
        resources: desired,
        digest: desired_digest,
        cluster,
        ..
    } = target;
    let resource_budget = crate::resource_budget::assess(&environment);
    if matches!(
        options.mode,
        Mode::Plan | Mode::Diff | Mode::Up | Mode::Apply
    ) {
        let cluster_warnings = cluster.iter().flat_map(|cluster| &cluster.warnings);
        for warning in resource_budget.warnings.iter().chain(cluster_warnings) {
            eprintln!("WARN: {warning}");
        }
    }
    require_supported(&environment, effective_mode)?;

    // Plan and apply use the same live ownership gate, before acquiring a lease
    // or creating any network. Force never authorizes touching a foreign owner.
    if effective_mode != Mode::Down && !environment.spec.networks.is_empty() {
        validate_network_ownership(&environment, &rpc(socket_path, "net.list", json!({}))?)?;
        if let Some(pins) = &pins {
            pins.check_files()?;
        }
    }

    if matches!(options.mode, Mode::Plan | Mode::Diff) {
        let plan = build_plan(effective_mode, desired, actual);
        let mut output = plan_output(&stack_id, &plan);
        output["resource_budget"] = json!(resource_budget);
        output["journal"] = journal_summary(&state, &desired_digest);
        if let Some(cluster) = &cluster {
            output["cluster"] = cluster.json();
        }
        return Ok(output);
    }
    if options.mode == Mode::Adopt {
        return adopt_report(&stack_id, &desired, &actual, socket_path);
    }
    let mut message = format!("{} completed", effective_mode.command());
    if effective_mode == Mode::Up {
        if let Some(unapplied) = unapplied_vm_changes(&desired, &actual) {
            message = format!("{message}; {unapplied}");
        }
    }
    let plan = Plan {
        pins,
        ..build_plan(effective_mode, desired, actual.clone())
    };
    let vm_ids = if effective_mode != Mode::Down {
        let vm_ids = dependency_order(&environment.spec.vms)?
            .into_iter()
            .map(|name| vm_runtime_id(&environment, &name))
            .collect::<Vec<_>>();
        // Refuse before anything changes; `up` cannot run without its disks.
        let storage = crate::storage::Storage::open(&crate::state_dir());
        for vm_id in &vm_ids {
            storage.require_for_up(vm_id)?;
        }
        progress.add_vm_jobs(&vm_ids);
        vm_ids
    } else {
        Vec::new()
    };

    let holder = holder();
    let mut begin = json!({
        "stack_id": stack_id,
        "holder": holder,
        "desired_hash": desired_digest,
        "mode": options.mode.command(),
        "purge": options.purge,
    });
    // Keep the entire deletion set locked across all steps. Do not start
    // a journal if identity changed while waiting for a writer.
    let _locks = if let Some(purge) = &purge {
        let locks = purge.lock()?;
        purge.recheck(options, socket_path, &stack_id)?;
        if !options.resume {
            begin["purge_plan"] = json!(purge.binding);
        }
        Some(locks)
    } else {
        None
    };
    if options.resume {
        // Mode and purge came from this journal. A later one can have the same hash.
        let id = state["journal"]["id"]
            .as_str()
            .filter(|id| !id.is_empty())
            .ok_or_else(|| Failure::new(EXIT_INCOMPLETE_JOURNAL, "incomplete journal has no ID"))?;
        begin["mode"] = json!("resume");
        begin["expected_journal_id"] = json!(id);
    }
    if !effective_purge {
        crate::stack::registry::announce(&options.config, &environment, socket_path);
    }
    let method = if options.resume {
        "stack.journal.resume"
    } else {
        "stack.begin"
    };
    let journal = rpc(socket_path, method, begin)?;
    let journal_id = journal["id"]
        .as_str()
        .ok_or_else(|| Failure::new(EXIT_SUPERVISOR, format!("invalid {method} response")))?
        .to_string();
    // Verify that the supervisor actually acquired the requested journal.
    if options.resume && state["journal"]["id"] != journal_id {
        return Err(Failure::new(
            EXIT_INCOMPLETE_JOURNAL,
            "journal changed before resume. Inspect the current journal with `vzctl plan`",
        ));
    }
    let heartbeat = LeaseHeartbeat::start(
        socket_path,
        &journal_id,
        &stack_id,
        &holder,
        Duration::from_secs(30),
    )?;
    if let Some(purge) = &purge {
        // A previous apply could have finished between inspection and
        // stack.begin. No controller, VM or network may be changed yet.
        if let Err(failure) = purge
            .check_journal(&journal)
            .and_then(|()| purge.recheck(options, socket_path, &stack_id))
        {
            heartbeat.stop()?;
            if !options.resume {
                rpc(
                    socket_path,
                    "stack.journal.abort",
                    json!({
                        "stack_id": stack_id, "holder": holder, "expected_journal_id": journal_id,
                        "reason": failure.message,
                    }),
                )?;
            }
            return Err(failure);
        }
    }
    if let Err(failure) = authorize_breaking(options.force, &plan.actions, confirm_breaking) {
        let _ = rpc(
            socket_path,
            "stack.abort",
            json!({"stack_id": stack_id, "holder": holder, "expected_journal_id": journal_id}),
        );
        return Err(failure);
    }
    let steps = steps_for(effective_mode);
    let resume_step = options.resume.then(|| journal["step"].as_str()).flatten();
    let start = if options.resume {
        resume_start_index(steps, effective_mode, resume_step)?
    } else {
        0
    };
    for step in &steps[..start] {
        progress.job_skip(&format!("step:{step}"), "bereits im Journal abgeschlossen");
        mark_resumed_vm_jobs(progress, &vm_ids, step);
    }

    for &step in &steps[start..] {
        heartbeat.check()?;
        let _deadline = deadline::StepDeadlineGuard::enter(step);
        progress.step_start(step);
        checkpoint(
            socket_path,
            &journal_id,
            &stack_id,
            &holder,
            step,
            "running",
            None,
        )?;
        let mut execution_options = options.clone();
        execution_options.mode = effective_mode;
        execution_options.purge = effective_purge;
        if let Err(failure) = execute_step(
            step,
            &execution_options,
            &environment,
            &plan,
            purge.as_ref(),
            socket_path,
            progress,
        ) {
            let _ = checkpoint(
                socket_path,
                &journal_id,
                &stack_id,
                &holder,
                step,
                "failed",
                Some(&failure.message),
            );
            progress.job_fail(&format!("step:{step}"), &failure.message);
            progress.finished(false, &failure.message);
            return Err(failure);
        }
        heartbeat.check()?;
        checkpoint(
            socket_path,
            &journal_id,
            &stack_id,
            &holder,
            step,
            "completed",
            None,
        )?;
        progress.step_done(step);
    }

    let final_resources = if effective_mode == Mode::Down && effective_purge {
        Vec::new()
    } else {
        recorded_resources(effective_mode, &plan.desired, actual.clone())
    };
    // Files are read again by subprocesses during apply. Refuse to commit an old
    // snapshot if a user edited the config or a referenced input in the meantime.
    let current = desired_state(options, effective_mode, &actual, plan.pins.as_ref())?;
    if current.digest != desired_digest {
        return Err(Failure::new(EXIT_INCOMPLETE_JOURNAL,
            "configuration or referenced inputs changed during apply; abort the journal and apply again"));
    }
    // Join before finish releases the lease, so a late heartbeat cannot race it.
    heartbeat.stop()?;
    rpc(
        socket_path,
        "stack.finish",
        json!({
            "id": journal_id,
            "stack_id": stack_id,
            "holder": holder,
            "resources": final_resources,
        }),
    )?;
    progress.finished(true, &message);
    if let Some(purge) = &purge {
        let mut output = purge.report(&stack_id, false);
        output["journal"] = json!({"id": journal_id, "status": "done"});
        output["resource_budget"] = json!(resource_budget);
        return Ok(output);
    }
    let mut output = json!({
        "message": message,
        "stack_id": stack_id,
        "journal": {"id": journal_id, "status": "done"},
        "actions": plan.actions,
        "changed": !plan.actions.is_empty() || options.mode == Mode::Down,
        "resource_budget": resource_budget,
    });
    if let Some(cluster) = &cluster {
        output["cluster"] = cluster.json();
    }
    Ok(output)
}

fn steps_for(mode: Mode) -> &'static [&'static str] {
    if mode == Mode::Down {
        DOWN_STEPS
    } else {
        APPLY_STEPS
    }
}

/// Supervisor placeholder step of a journal no step has checkpointed yet.
const JOURNAL_INITIAL_STEP: &str = "validate";

/// Index of the first step a resume executes; earlier steps are complete per
/// journal. An unknown step (other mode, older/newer vzctl) must never be
/// treated as "everything done" (#87 F51).
fn resume_start_index(
    steps: &[&str],
    mode: Mode,
    journal_step: Option<&str>,
) -> Result<usize, Failure> {
    let step = journal_step.unwrap_or(JOURNAL_INITIAL_STEP);
    if let Some(index) = steps.iter().position(|candidate| *candidate == step) {
        return Ok(index);
    }
    if step == JOURNAL_INITIAL_STEP {
        return Ok(0);
    }
    Err(Failure::new(
        EXIT_INCOMPLETE_JOURNAL,
        format!(
            "cannot resume: journal step {step:?} is not a {} step; inspect the journal or use --abort",
            mode.command()
        ),
    ))
}

fn mark_resumed_vm_jobs(progress: &mut ProgressReporter, vm_ids: &[String], step: &str) {
    let suffix = match step {
        "ensure_vms" => Some("create"),
        "start_helpers" => Some("start"),
        "await_agents" => Some("agent"),
        "await_cloud_init" => Some("cloud-init"),
        _ => None,
    };
    let Some(suffix) = suffix else {
        return;
    };
    for vm_id in vm_ids {
        progress.job_skip(
            &format!("vm:{vm_id}:{suffix}"),
            "bereits im Journal abgeschlossen",
        );
    }
}

fn execute_step(
    step: &str,
    options: &Options,
    environment: &Environment,
    plan: &Plan,
    purge: Option<&PurgePlan>,
    socket_path: &Path,
    progress: &mut ProgressReporter,
) -> Result<(), Failure> {
    match step {
        "ensure_nets" => ensure_networks(
            environment,
            options.force,
            plan,
            &options.config,
            socket_path,
            progress,
        ),
        "ensure_dns" => ensure_dns(environment, &options.config, socket_path, progress),
        "ensure_images" => match &plan.pins {
            Some(pins) => pins.check_files(),
            None => ensure_images(environment, progress),
        },
        "ensure_vms" => ensure_vms(environment, plan, &options.config, socket_path, progress),
        "attach_nets" => {
            preflight_replacements(
                environment,
                plan,
                &options.config,
                ReplacementCheck::BeforeAttachments,
            )?;
            // Only a stopped VM can be detached.
            retain_moved_vms(plan, socket_path, progress)?;
            ensure_attachments(environment, options.mode, plan, socket_path, progress)?;
            prune_networks(environment, options.mode, plan, socket_path)
        }
        "start_helpers" => start_helpers(environment, socket_path, progress),
        "await_agents" => {
            // Resume often lands here after a failed await while helpers already
            // exited — re-run start_helpers before waiting again.
            if options.resume {
                start_helpers(environment, socket_path, progress)?;
            }
            await_helpers(environment, socket_path, progress)
        }
        "await_cloud_init" => await_cloud_init(environment, plan, socket_path, progress),
        "ensure_guest_utils" => ensure_guest_utils(environment, socket_path, progress),
        "ensure_docker_project_mount" => {
            ensure_docker_project_mount(environment, &options.config, progress)?;
            update_declared_mounts(environment, plan, &options.config, &mut |args| {
                run_mount_command(args, progress)
            })
        }
        "ensure_ca" => ensure_ca(environment),
        "ensure_oidc" => {
            withdraw_disabled_edge(environment, plan, "oidc", socket_path)?;
            ensure_oidc(environment, &options.config, socket_path)
        }
        "ensure_ingress"
            if !environment.spec.service_claims.is_empty()
                || !environment.spec.kubernetes.clusters.is_empty() =>
        {
            withdraw_disabled_edge(environment, plan, "ingress", socket_path)
        }
        "ensure_ingress" => {
            withdraw_disabled_edge(environment, plan, "ingress", socket_path)?;
            ensure_ingress(environment, socket_path)
        }
        "ensure_ca_rollout" => ensure_ca_rollout(environment, socket_path),
        "ensure_oidc_inject" => ensure_oidc_inject(environment, socket_path),
        "ensure_docker_context" => ensure_docker_context(environment),
        "ensure_containers" => {
            ensure_containers(environment, plan, &options.config, socket_path, progress)
        }
        "ensure_service_claims" => {
            ensure_service_claims(environment, &options.config, socket_path, progress)
        }
        "ensure_kubernetes" => crate::kubernetes::ensure(
            environment,
            &options.config,
            socket_path,
            &crate::state_dir(),
            progress,
        )
        .map_err(|error| Failure::new(EXIT_OPERATION, format!("Kubernetes reconcile: {error}"))),
        "ensure_ports" => ensure_ports(environment, socket_path),
        "apply_routes_policies" => apply_routes(environment, plan, socket_path),
        "disable_service_controllers" => {
            // The first checkpoint crosses another process boundary. Recheck
            // before the first change, even if a writer ignored the locks.
            if let Some(purge) = purge {
                purge.verify_files(options)?;
            }
            rpc(
                socket_path,
                "controller.unregister",
                json!({"project":environment.spec.project}),
            )
            .map(|_| ())
        }
        "purge_ingress" => purge_ingress(environment, socket_path),
        "purge_dns_records" => purge_dns_records(environment, socket_path),
        "purge_oidc" => purge_oidc(environment, socket_path),
        "stop_helpers" => match purge {
            Some(purge) => purge.stop(options, environment, socket_path),
            None => stop_helpers(environment, socket_path),
        },
        "detach_nets" if let Some(purge) = purge => purge.detach(options, environment, socket_path),
        "destroy_managed" if let Some(purge) = purge => {
            purge.destroy(options, environment, socket_path)
        }
        "purge_docker_context" if options.purge => purge_docker_context(environment),
        "purge_ports" if let Some(purge) = purge => purge.remove_ports(environment, socket_path),
        "dns_cleanup" if options.purge && environment.spec.dns.host_resolver => {
            run_self_privileged(
                &[
                    "dns",
                    "uninstall-resolver",
                    "--project",
                    &environment.spec.project,
                    "--format",
                    "json",
                ],
                progress,
            )
            .map(|_| ())
        }
        _ => Ok(()),
    }
}

fn parse(mode: &str, mut args: impl Iterator<Item = String>) -> Result<Options, Failure> {
    let mode = match mode {
        "plan" => Mode::Plan,
        "diff" => Mode::Diff,
        "up" => Mode::Up,
        "apply" => Mode::Apply,
        "down" => Mode::Down,
        "adopt" => Mode::Adopt,
        _ => return Err(Failure::new(EXIT_USAGE, "unknown reconcile command")),
    };
    let mut config = PathBuf::from(".");
    let mut format = Format::Human;
    let mut locked = false;
    let mut force = false;
    let mut resume = false;
    let mut abort = false;
    let mut journal_id = None;
    let mut abort_reason = None;
    let mut purge = false;
    let mut dry_run = false;
    let mut plan_id = None;
    let mut progress_explicit: Option<ProgressMode> = None;
    while let Some(argument) = args.next() {
        match argument.as_str() {
            "-C" | "--config" => {
                config = PathBuf::from(
                    args.next()
                        .ok_or_else(|| Failure::new(EXIT_USAGE, "-C requires a path"))?,
                );
            }
            "--format" => {
                format = match args.next().as_deref() {
                    Some("human") => Format::Human,
                    Some("json") => Format::Json,
                    _ => return Err(Failure::new(EXIT_USAGE, "--format requires human or json")),
                }
            }
            "--progress" if matches!(mode, Mode::Apply | Mode::Up | Mode::Down) => {
                let value = args.next().ok_or_else(|| {
                    Failure::new(EXIT_USAGE, "--progress requires plain, ui, or off")
                })?;
                progress_explicit = Some(
                    parse_progress_flag(Some(&value))
                        .map_err(|message| Failure::new(EXIT_USAGE, message))?,
                );
            }
            "--locked" if matches!(mode, Mode::Plan | Mode::Apply) => locked = true,
            "--force" if matches!(mode, Mode::Apply | Mode::Up) => force = true,
            "--resume" if mode == Mode::Apply => resume = true,
            "--abort" if mode == Mode::Apply => abort = true,
            "--journal-id" if mode == Mode::Apply => {
                if journal_id.is_some() {
                    return Err(Failure::new(EXIT_USAGE, "duplicate --journal-id"));
                }
                let id = args.next().filter(|id| {
                    !id.is_empty() && !id.starts_with('-') && !id.contains(char::is_whitespace)
                });
                journal_id = Some(id.ok_or_else(|| {
                    Failure::new(EXIT_USAGE, "--journal-id requires a non-empty ID")
                })?);
            }
            "--reason" if mode == Mode::Apply => {
                abort_reason = Some(
                    args.next()
                        .ok_or_else(|| Failure::new(EXIT_USAGE, "--reason requires a text"))?,
                );
            }
            "--purge" if mode == Mode::Down => purge = true,
            "--dry-run" if mode == Mode::Down => dry_run = true,
            "--plan-id" if mode == Mode::Down => {
                if plan_id.is_some() {
                    return Err(Failure::new(EXIT_USAGE, "duplicate --plan-id"));
                }
                plan_id = Some(
                    args.next()
                        .filter(|id| {
                            id.len() == 64
                                && id
                                    .bytes()
                                    .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
                        })
                        .ok_or_else(|| {
                            Failure::new(
                                EXIT_USAGE,
                                "--plan-id requires a lowercase SHA-256 digest",
                            )
                        })?,
                );
            }
            _ => {
                return Err(Failure::new(
                    EXIT_USAGE,
                    format!("unknown {} option: {argument}", mode.command()),
                ))
            }
        }
    }
    if resume && abort {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            "apply accepts only one of --resume or --abort",
        ));
    }
    if (dry_run || plan_id.is_some()) && !purge {
        return Err(Failure::new(
            EXIT_USAGE,
            "--dry-run and --plan-id require down --purge",
        ));
    }
    if dry_run && plan_id.is_some() {
        return Err(Failure::new(EXIT_USAGE, "choose --dry-run or --plan-id"));
    }
    if abort && locked {
        return Err(Failure::new(
            EXIT_USAGE,
            "--locked cannot be combined with --abort",
        ));
    }
    if journal_id.is_some() && !resume && !abort {
        return Err(Failure::new(
            EXIT_USAGE,
            "--journal-id requires --resume or --abort",
        ));
    }
    if abort_reason.is_some() && !abort {
        return Err(Failure::new(EXIT_USAGE, "--reason requires --abort"));
    }
    Ok(Options {
        mode,
        config,
        format,
        locked,
        force,
        resume,
        abort,
        journal_id,
        abort_reason,
        purge,
        dry_run,
        plan_id,
        // A preview never starts a dashboard, job, or event subscription.
        progress: if dry_run {
            ProgressMode::Off
        } else {
            resolve_progress_mode(
                progress_explicit,
                format == Format::Human,
                matches!(mode, Mode::Up | Mode::Apply),
            )
        },
    })
}

fn confirm_breaking(actions: &[PlanAction]) -> Result<bool, Failure> {
    if !std::io::stdin().is_terminal() {
        return Ok(false);
    }
    eprintln!("Breaking changes:");
    for action in actions.iter().filter(|action| action.breaking) {
        eprintln!(
            "  {} {} {}: {}",
            action.action, action.kind, action.name, action.reason
        );
    }
    eprint!("Continue? [y/N] ");
    std::io::stderr()
        .flush()
        .map_err(|error| Failure::new(EXIT_INVALID_INPUT, error.to_string()))?;
    let mut answer = String::new();
    std::io::stdin()
        .read_line(&mut answer)
        .map_err(|error| Failure::new(EXIT_INVALID_INPUT, error.to_string()))?;
    Ok(matches!(
        answer.trim().to_ascii_lowercase().as_str(),
        "y" | "yes"
    ))
}

fn requested_format(args: &[String]) -> Format {
    args.windows(2)
        .find(|pair| pair[0] == "--format" && pair[1] == "json")
        .map(|_| Format::Json)
        .unwrap_or(Format::Human)
}

fn holder() -> String {
    let host = std::env::var("HOSTNAME").unwrap_or_else(|_| "localhost".to_string());
    format!("{host}:{}", std::process::id())
}

fn emit_success(options: &Options, output: &Value) {
    let mut envelope = json!({
        "apiVersion": API_VERSION,
        "command": options.mode.command(),
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": output["message"],
            "changed": output["changed"],
            "actions": output["actions"].as_array().map(Vec::len).unwrap_or(0),
            "resource_budget": output["resource_budget"],
        },
        "stack_id": output["stack_id"],
        "journal": output.get("journal").cloned().unwrap_or(Value::Null),
        "actions": output["actions"],
    });
    if output.get("plan_id").is_some() {
        for field in ["dry_run", "plan_id", "config_revision", "executable"] {
            envelope[field] = output[field].clone();
        }
        if let Some(disks) = output.get("abandoned_disks") {
            envelope["abandoned_disks"] = disks.clone();
        }
    }
    match options.format {
        Format::Json => println!("{envelope}"),
        Format::Human => {
            println!("{}", output["message"].as_str().unwrap_or("ok"));
            if let Some(id) = output["plan_id"].as_str() {
                println!("plan_id {id}");
                for action in output["actions"].as_array().into_iter().flatten() {
                    let mut details = String::new();
                    for field in [
                        "owner",
                        "host",
                        "vm_id",
                        "instance_id",
                        "state",
                        "path",
                        "cidr",
                    ] {
                        if let Some(value) = action[field].as_str() {
                            details.push_str(&format!(" {field}={}", value.escape_debug()));
                        }
                    }
                    for field in ["external", "read_only"] {
                        if let Some(value) = action[field].as_bool() {
                            details.push_str(&format!(" {field}={value}"));
                        }
                    }
                    println!(
                        "{} {} {}{} — {}",
                        action["action"].as_str().unwrap_or("?"),
                        action["kind"].as_str().unwrap_or("?"),
                        action["name"].as_str().unwrap_or("?").escape_debug(),
                        details,
                        action["reason"].as_str().unwrap_or("?")
                    );
                }
                return;
            }
            if let Some(hint) = journal_hint(&output["journal"]) {
                println!("{hint}");
            }
            for action in output["actions"].as_array().into_iter().flatten() {
                println!(
                    "{} {} {}{}",
                    action["action"].as_str().unwrap_or("?"),
                    action["kind"].as_str().unwrap_or("?"),
                    action["name"].as_str().unwrap_or("?"),
                    if action["breaking"] == true {
                        " [breaking]"
                    } else {
                        ""
                    }
                );
            }
        }
    }
}

fn emit_failure(format: Format, command: &str, failure: &Failure) {
    eprintln!("{}", failure.message);
    if format == Format::Json {
        println!(
            "{}",
            json!({
                "apiVersion": API_VERSION,
                "command": command,
                "status": "fail",
                "exit_code": failure.code,
                "summary": {"message": failure.message},
                "actions": [],
            })
        );
    }
}

#[cfg(test)]
mod hosts_tests;
#[cfg(test)]
mod tests;

/// Reconcile a projected claim configuration through the existing host edge pipeline.
pub(crate) fn reconcile_claim_edge(
    environment: &Environment,
    config_file: &Path,
    socket: &Path,
    kind: crate::controllers::ServiceKind,
    guard: &dyn Fn() -> Result<(), String>,
) -> Result<(), String> {
    guard()?;
    ensure_ca(environment).map_err(|error| error.message)?;
    let guard = || guard().map_err(|error| Failure::new(EXIT_OPERATION, error));
    match kind {
        crate::controllers::ServiceKind::Oidc => {
            ensure_oidc_guarded(environment, config_file, socket, &guard)
        }
        crate::controllers::ServiceKind::Ingress => {
            ensure_ingress_guarded(environment, socket, &guard)
        }
        _ => return Err("claim kind does not use the host edge controller".into()),
    }
    .map_err(|error| error.message)
}
