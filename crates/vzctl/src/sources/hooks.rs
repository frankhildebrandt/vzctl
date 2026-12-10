//! Source hooks (`spec.sources.*.hooks`): host shell commands around an
//! update's apply. They are code from the repository, so they only run once
//! the host trusted exactly this set of commands (identified by its hash).
use super::checkout::Checkout;
use super::process;
use crate::config::{Environment, SourceHooks};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::process::{Command, Stdio};
use std::time::Duration;

const HOOK_TIMEOUT: Duration = Duration::from_secs(15 * 60);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Phase {
    PreApply,
    PostApply,
}

impl Phase {
    fn label(self) -> &'static str {
        match self {
            Phase::PreApply => "preApply",
            Phase::PostApply => "postApply",
        }
    }

    fn commands(self, hooks: &SourceHooks) -> &[String] {
        match self {
            Phase::PreApply => &hooks.pre_apply,
            Phase::PostApply => &hooks.post_apply,
        }
    }
}

/// Declared hooks by source name; sources without hooks are left out.
pub(crate) fn declared(environment: &Environment) -> BTreeMap<&str, &SourceHooks> {
    environment
        .spec
        .sources
        .iter()
        .filter(|(_, source)| !source.hooks.is_empty())
        .map(|(name, source)| (name.as_str(), &source.hooks))
        .collect()
}

/// Stable SHA-256 over all declared hooks; `None` when there are none.
/// Any added, removed or edited command changes the hash.
pub(crate) fn hooks_hash(environment: &Environment) -> Option<String> {
    let hooks = declared(environment);
    if hooks.is_empty() {
        return None;
    }
    let canonical = serde_json::to_vec(&hooks).expect("hooks always serialize");
    let digest = Sha256::digest(canonical);
    Some(digest.iter().map(|byte| format!("{byte:02x}")).collect())
}

/// Runs one phase for every source in name order, stopping at the first
/// failing command. Output goes to stderr (the job log); stdout stays JSON.
pub(crate) fn run_phase(
    phase: Phase,
    environment: &Environment,
    checkouts: &[Checkout],
) -> Result<(), String> {
    for (name, hooks) in declared(environment) {
        let Some(checkout) = checkouts.iter().find(|checkout| checkout.name == name) else {
            continue;
        };
        for command in phase.commands(hooks) {
            run_hook(phase, checkout, command)?;
        }
    }
    Ok(())
}

fn run_hook(phase: Phase, checkout: &Checkout, command: &str) -> Result<(), String> {
    eprintln!("hook {} {}: {command}", phase.label(), checkout.name);
    let mut shell = Command::new("/bin/sh");
    shell
        .arg("-c")
        .arg(command)
        .current_dir(&checkout.dir)
        .env("VZCTL_SOURCE", &checkout.name)
        .env("VZCTL_HOOK_PHASE", phase.label())
        .stdout(Stdio::from(std::io::stderr()))
        .stderr(Stdio::inherit());
    let finished = process::run(&mut shell, HOOK_TIMEOUT).map_err(|error| {
        format!(
            "hook {} of {} failed ({error}): {command}",
            phase.label(),
            checkout.name
        )
    })?;
    if finished.success {
        Ok(())
    } else {
        Err(format!(
            "hook {} of {} failed (exit {}): {command}",
            phase.label(),
            checkout.name,
            finished
                .code
                .map_or_else(|| "signal".to_string(), |code| code.to_string())
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::validate_source;
    use crate::sources::checkout::Origin;
    use serde_json::{json, Value};
    use std::fs;

    fn environment(sources: Value) -> Environment {
        let mut document: Value = serde_yaml::from_str(include_str!(
            "../../tests/fixtures/validate/valid-full.yaml"
        ))
        .unwrap();
        document["spec"]["sources"] = sources;
        validate_source(&serde_yaml::to_string(&document).unwrap()).unwrap()
    }

    fn with_hooks(pre: &[&str], post: &[&str]) -> Environment {
        environment(json!({"self": {"path": ".", "hooks": {"preApply": pre, "postApply": post}}}))
    }

    #[test]
    fn hash_is_absent_without_hooks_and_changes_with_any_command() {
        assert_eq!(
            hooks_hash(&environment(json!({"self": {"path": "."}}))),
            None
        );
        let base = hooks_hash(&with_hooks(&["make a"], &[])).unwrap();
        assert_eq!(hooks_hash(&with_hooks(&["make a"], &[])).unwrap(), base);
        assert_ne!(hooks_hash(&with_hooks(&["make b"], &[])).unwrap(), base);
        assert_ne!(hooks_hash(&with_hooks(&[], &["make a"])).unwrap(), base);
    }

    #[test]
    fn phase_runs_in_checkout_and_stops_at_first_failure() {
        let dir = std::env::temp_dir().join(format!("vzctl-hooks-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let checkout = Checkout {
            name: "self".into(),
            dir: dir.clone(),
            origin: Origin::Local,
            branch: None,
        };
        let ok = with_hooks(&["echo $VZCTL_HOOK_PHASE > phase.txt"], &[]);
        run_phase(Phase::PreApply, &ok, std::slice::from_ref(&checkout)).unwrap();
        assert_eq!(
            fs::read_to_string(dir.join("phase.txt")).unwrap().trim(),
            "preApply"
        );

        let failing = with_hooks(&[], &["exit 3", "touch never.txt"]);
        let error = run_phase(Phase::PostApply, &failing, &[checkout]).unwrap_err();
        assert!(error.contains("exit 3"), "{error}");
        assert!(!dir.join("never.txt").exists());
        let _ = fs::remove_dir_all(&dir);
    }
}
