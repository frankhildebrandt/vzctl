//! `stack sources update`: fetch → fast-forward → gate → preflight → preApply → recover
//! journal → apply → postApply. Without `confirm` the gate stops before
//! anything runs when the plan has breaking actions or the hooks are not
//! trusted by the host.
use super::checkout::Checkout;
use super::hooks::{self, Phase};
use super::process;
use super::recovery::{self, Journal, Recovery};
use super::sync::{fetch, pull, PullOutcome, PullResult};
use super::worktree::lock_updates;
use super::{inspect, SourceStatus};
use crate::config::{validate_path, Environment};
use serde::Serialize;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

/// Plan only talks to the supervisor; apply may bake images and build containers.
const PLAN_TIMEOUT: Duration = Duration::from_secs(5 * 60);
const APPLY_TIMEOUT: Duration = Duration::from_secs(3 * 3600);

pub(crate) struct UpdateRequest<'a> {
    pub(crate) config_file: &'a Path,
    pub(crate) checkouts: &'a [Checkout],
    /// Apply always affects the whole stack, including an unselected source.
    pub(crate) all_checkouts: &'a [Checkout],
    /// The user confirmed breaking actions and the current hooks.
    pub(crate) confirm: bool,
    /// Hash of the hooks the host trusts (see [`hooks::hooks_hash`]).
    pub(crate) trusted_hooks: Option<&'a str>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum UpdateResult {
    UpToDate,
    /// Updates exist but every one is blocked (dirty, diverged, …).
    Blocked,
    /// Pulled; apply waits for the user (breaking plan or untrusted hooks).
    AwaitingConfirmation,
    Applied,
    Failed,
}

#[derive(Debug, Serialize)]
pub(crate) struct UpdateReport {
    pub(crate) result: UpdateResult,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) reason: Option<String>,
    /// What the update did with an incomplete journal before applying.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) recovery: Option<String>,
    pub(crate) pulled: Vec<PullOutcome>,
    /// Breaking plan actions that need confirmation.
    pub(crate) breaking: Vec<Value>,
    /// Hash of the hooks in the (pulled) config; pass it back once trusted.
    pub(crate) hooks_hash: Option<String>,
    pub(crate) hooks_trusted: bool,
    pub(crate) sources: Vec<SourceStatus>,
}

/// What the gate allows after the pull.
#[derive(Debug, Eq, PartialEq)]
enum Gate {
    Nothing,
    Wait(String),
    Apply,
}

/// Auto (unconfirmed) runs only apply what a pull brought in; a confirmed
/// run also applies pending changes of an earlier, gated update.
fn gate(confirm: bool, pulled_any: bool, hooks_trusted: bool, breaking: usize) -> Gate {
    match (confirm, pulled_any) {
        (true, _) => Gate::Apply,
        (false, false) => Gate::Nothing,
        _ if !hooks_trusted => Gate::Wait("hooks are new or changed and need approval".into()),
        _ if breaking > 0 => Gate::Wait(format!("plan has {breaking} breaking action(s)")),
        _ => Gate::Apply,
    }
}

pub(crate) fn update(request: &UpdateRequest) -> UpdateReport {
    let _locks = match lock_updates(request.all_checkouts) {
        Ok(locks) => locks,
        Err(error) => return blocked(error.message, Vec::new()),
    };
    let sources: Vec<_> = request.all_checkouts.iter().map(inspect).collect();
    if let Some(source) = sources
        .iter()
        .find(|source| source.temporary_branch.is_some())
    {
        return blocked(
            format!(
                "return {} to its original branch before updating",
                source.name
            ),
            sources,
        );
    }
    let fetched: Vec<SourceStatus> = request.checkouts.iter().map(fetch).collect();
    let pulled: Vec<PullOutcome> = request.checkouts.iter().map(pull).collect();
    let mut report = UpdateReport {
        result: UpdateResult::UpToDate,
        reason: None,
        recovery: None,
        pulled,
        breaking: Vec::new(),
        hooks_hash: None,
        hooks_trusted: true,
        sources: Vec::new(),
    };
    let outcome = continue_after_pull(request, &fetched, &mut report);
    if let Err(error) = outcome {
        report.result = UpdateResult::Failed;
        report.reason = Some(error);
    }
    // On a no-op, keep the fetch status. Local refs can look current after a
    // network error and must not clear a previous update failure.
    report.sources = if report.result == UpdateResult::UpToDate {
        fetched
    } else {
        request.checkouts.iter().map(inspect).collect()
    };
    report
}

fn blocked(reason: String, sources: Vec<SourceStatus>) -> UpdateReport {
    UpdateReport {
        result: UpdateResult::Blocked,
        reason: Some(reason),
        recovery: None,
        pulled: Vec::new(),
        breaking: Vec::new(),
        hooks_hash: None,
        hooks_trusted: false,
        sources,
    }
}

fn continue_after_pull(
    request: &UpdateRequest,
    fetched: &[SourceStatus],
    report: &mut UpdateReport,
) -> Result<(), String> {
    if let Some(failed) = report
        .pulled
        .iter()
        .find(|p| p.result == PullResult::Failed)
    {
        return Err(format!(
            "pull of {} failed: {}",
            failed.name,
            failed.reason.as_deref().unwrap_or("?")
        ));
    }
    let pulled_any = report.pulled.iter().any(|p| p.result == PullResult::Pulled);
    // The pull may have changed the config itself: always re-read it.
    let environment = validate_path(request.config_file)
        .map_err(|issues| format!("config after pull is invalid: {}", issues[0].message))?;
    report.hooks_hash = hooks::hooks_hash(&environment);
    report.hooks_trusted =
        report.hooks_hash.is_none() || report.hooks_hash.as_deref() == request.trusted_hooks;

    let plan = if request.confirm || !pulled_any {
        Value::Null
    } else {
        run_vzctl(request.config_file, vec!["plan".into()], PLAN_TIMEOUT)?
    };
    let breaking = breaking_actions(&plan);
    match gate(
        request.confirm,
        pulled_any,
        report.hooks_trusted,
        breaking.len(),
    ) {
        Gate::Nothing => {
            report.result = idle_result(fetched);
            report.reason = blocked_reason(fetched);
        }
        Gate::Wait(reason) => {
            report.result = UpdateResult::AwaitingConfirmation;
            report.reason = Some(match Journal::from_plan(&plan) {
                Some(journal) => format!("{reason}; {}", journal.describe()),
                None => reason,
            });
            report.breaking = breaking;
        }
        Gate::Apply => {
            report.recovery = apply_with_hooks(request, &environment)?;
            report.result = UpdateResult::Applied;
        }
    }
    Ok(())
}

fn idle_result(fetched: &[SourceStatus]) -> UpdateResult {
    if fetched.iter().any(|status| status.behind > 0) {
        UpdateResult::Blocked
    } else {
        UpdateResult::UpToDate
    }
}

fn blocked_reason(fetched: &[SourceStatus]) -> Option<String> {
    let blocked = fetched
        .iter()
        .filter(|status| status.behind > 0)
        .map(|status| format!("{} is {}", status.name, status.state.as_str()))
        .collect::<Vec<_>>();
    (!blocked.is_empty()).then(|| blocked.join(", "))
}

/// Returns what was done with an incomplete journal, if there was one. The
/// journal is judged after preApply, because hooks may change referenced
/// inputs and with them the desired hash.
fn apply_with_hooks(
    request: &UpdateRequest,
    environment: &Environment,
) -> Result<Option<String>, String> {
    if !environment.spec.vms.is_empty() {
        crate::guest_utils::preflight(&crate::state_dir())
            .map_err(|error| format!("guest-utils preflight failed before preApply: {error}"))?;
    }
    hooks::run_phase(Phase::PreApply, environment, request.checkouts)?;
    let plan = run_vzctl(request.config_file, vec!["plan".into()], PLAN_TIMEOUT)?;
    let journal = Journal::from_plan(&plan);
    let recovery = recovery::decide(journal.as_ref());
    let note = journal
        .as_ref()
        .map(|journal| recovery_note(&recovery, journal));
    if let Some(note) = &note {
        eprintln!("{note}");
    }
    for args in recovery::apply_commands(&recovery, request.confirm)? {
        run_vzctl(request.config_file, args, APPLY_TIMEOUT)?;
    }
    hooks::run_phase(Phase::PostApply, environment, request.checkouts)
        .map_err(|error| recovery::post_apply_error(&recovery, journal.as_ref(), error))?;
    Ok(note)
}

fn recovery_note(recovery: &Recovery, journal: &Journal) -> String {
    let action = match recovery {
        Recovery::Resume => "resuming it",
        Recovery::Supersede => "aborting it as superseded and applying again",
        Recovery::Fresh | Recovery::Refuse(_) => "leaving it untouched",
    };
    format!("{}: {action}", journal.describe())
}

fn breaking_actions(plan: &Value) -> Vec<Value> {
    plan["actions"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|action| action["breaking"] == true)
        .cloned()
        .collect()
}

/// Runs `vzctl <args> -C <config> --format json`; progress (stderr) passes
/// through to the job log, the JSON envelope is parsed from stdout.
fn run_vzctl(
    config_file: &Path,
    mut args: Vec<String>,
    timeout: Duration,
) -> Result<Value, String> {
    let executable: PathBuf = std::env::current_exe()
        .map_err(|error| format!("cannot resolve vzctl executable: {error}"))?;
    args.extend(["-C".into(), config_file.display().to_string()]);
    args.extend(["--format".into(), "json".into()]);
    let mut command = Command::new(executable);
    command
        .args(&args)
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit());
    let finished = process::run(&mut command, timeout)?;
    let envelope: Value = serde_json::from_slice(&finished.stdout).unwrap_or(Value::Null);
    if finished.success {
        Ok(envelope)
    } else {
        let message = envelope["summary"]["message"]
            .as_str()
            .unwrap_or("no details");
        Err(format!("vzctl {} failed: {message}", args[0]))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unconfirmed_runs_only_apply_what_they_pulled() {
        assert_eq!(gate(false, false, true, 0), Gate::Nothing);
        assert_eq!(gate(false, true, true, 0), Gate::Apply);
    }

    #[test]
    fn breaking_plans_and_untrusted_hooks_wait_for_the_user() {
        assert!(
            matches!(gate(false, true, true, 2), Gate::Wait(reason) if reason.contains("2 breaking"))
        );
        assert!(
            matches!(gate(false, true, false, 0), Gate::Wait(reason) if reason.contains("hooks"))
        );
    }

    #[test]
    fn confirmation_applies_even_without_new_commits() {
        assert_eq!(gate(true, false, false, 3), Gate::Apply);
    }
}
