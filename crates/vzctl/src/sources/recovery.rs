//! What `stack sources update` does with an incomplete apply journal left by
//! an earlier, failed apply. Only the journal changes: nothing here creates
//! or replaces networks, VMs or the CA.
use serde_json::Value;

/// Reason stored on a journal that a newer desired config replaced.
pub(crate) const SUPERSEDED: &str = "superseded: desired config changed; applied again";

/// The incomplete journal as `vzctl plan --format json` reports it.
#[derive(Debug, Eq, PartialEq)]
pub(crate) struct Journal {
    pub(crate) id: String,
    pub(crate) step: String,
    pub(crate) mode: String,
    pub(crate) error: Option<String>,
    /// The desired config still has the hash the journal started with.
    pub(crate) resumable: bool,
}

#[derive(Debug, Eq, PartialEq)]
pub(crate) enum Recovery {
    /// No incomplete journal: a plain apply.
    Fresh,
    /// Same desired config: continue where the journal stopped.
    Resume,
    /// Config changed since: close the stale journal, then apply anew.
    Supersede,
    /// Needs a human (e.g. an unfinished `down`).
    Refuse(String),
}

impl Journal {
    pub(crate) fn from_plan(envelope: &Value) -> Option<Self> {
        let journal = &envelope["journal"];
        Some(Self {
            id: journal["id"].as_str()?.to_string(),
            step: journal["step"].as_str().unwrap_or("?").to_string(),
            mode: journal["mode"].as_str().unwrap_or("apply").to_string(),
            error: journal["error"].as_str().map(str::to_string),
            resumable: journal["resumable"].as_bool()?,
        })
    }

    /// One line for reasons and logs: id, step, cause and whether resume works.
    pub(crate) fn describe(&self) -> String {
        let cause = self
            .error
            .as_deref()
            .map(|error| format!(" ({error})"))
            .unwrap_or_default();
        let resume = if self.resumable {
            "config unchanged, resumable"
        } else {
            "config changed, not resumable"
        };
        format!(
            "incomplete journal {} at {}{cause}; {resume}",
            self.id, self.step
        )
    }
}

/// An unfinished `down` is never continued or replaced by an update: both
/// would undo what the user asked for.
pub(crate) fn decide(journal: Option<&Journal>) -> Recovery {
    match journal {
        None => Recovery::Fresh,
        Some(journal) if journal.mode == "down" => Recovery::Refuse(format!(
            "{}; it belongs to `vzctl down`: finish it with `vzctl apply --resume` or drop it with `vzctl apply --abort`",
            journal.describe()
        )),
        Some(journal) if journal.resumable => Recovery::Resume,
        Some(_) => Recovery::Supersede,
    }
}

/// The `vzctl` invocations for a recovery; `force` confirms breaking actions.
pub(crate) fn apply_commands(recovery: &Recovery, force: bool) -> Result<Vec<Vec<String>>, String> {
    let apply = |extra: &[&str]| {
        let mut args = vec!["apply".to_string()];
        args.extend(extra.iter().map(|arg| arg.to_string()));
        if force {
            args.push("--force".into());
        }
        args
    };
    match recovery {
        Recovery::Fresh => Ok(vec![apply(&[])]),
        Recovery::Resume => Ok(vec![apply(&["--resume"])]),
        Recovery::Supersede => Ok(vec![
            ["apply", "--abort", "--reason", SUPERSEDED]
                .map(str::to_string)
                .to_vec(),
            apply(&[]),
        ]),
        Recovery::Refuse(reason) => Err(reason.clone()),
    }
}

/// Mark a failed postApply after a successful resume so the watcher can settle it.
pub(super) fn post_apply_error(
    recovery: &Recovery,
    journal: Option<&Journal>,
    error: String,
) -> String {
    match (recovery, journal) {
        (Recovery::Resume, Some(journal)) => {
            format!(
                "vzctl apply --resume completed journal {}. {error}",
                journal.id
            )
        }
        _ => error,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn journal(mode: &str, resumable: bool) -> Journal {
        Journal {
            id: "433a912c".into(),
            step: "ensure_ca_rollout".into(),
            mode: mode.into(),
            error: Some("No space left on device".into()),
            resumable,
        }
    }

    #[test]
    fn reads_the_journal_of_a_plan_envelope() {
        let envelope = json!({"journal": {
            "id": "j1", "step": "ensure_ca_rollout", "status": "failed",
            "mode": "apply", "error": "disk full", "resumable": true,
        }});
        assert_eq!(
            Journal::from_plan(&envelope),
            Some(Journal {
                id: "j1".into(),
                step: "ensure_ca_rollout".into(),
                mode: "apply".into(),
                error: Some("disk full".into()),
                resumable: true,
            })
        );
        assert_eq!(Journal::from_plan(&json!({"journal": null})), None);
        // An older vzctl without `resumable` must not be guessed at.
        assert_eq!(Journal::from_plan(&json!({"journal": {"id": "j1"}})), None);
    }

    #[test]
    fn same_config_resumes_and_changed_config_supersedes() {
        assert_eq!(decide(None), Recovery::Fresh);
        assert_eq!(decide(Some(&journal("apply", true))), Recovery::Resume);
        assert_eq!(decide(Some(&journal("up", false))), Recovery::Supersede);
    }

    #[test]
    fn an_unfinished_down_is_left_to_the_user() {
        let Recovery::Refuse(reason) = decide(Some(&journal("down", true))) else {
            panic!("down journal must be refused");
        };
        assert!(reason.contains("433a912c") && reason.contains("vzctl down"));
    }

    #[test]
    fn supersede_aborts_with_a_reason_before_applying() {
        let commands = apply_commands(&Recovery::Supersede, true).unwrap();
        assert_eq!(commands[0], ["apply", "--abort", "--reason", SUPERSEDED]);
        assert_eq!(commands[1], ["apply", "--force"]);
        assert_eq!(
            apply_commands(&Recovery::Resume, false).unwrap(),
            [["apply", "--resume"]]
        );
        assert!(apply_commands(&Recovery::Refuse("x".into()), true).is_err());
    }

    #[test]
    fn only_a_completed_resume_marks_the_post_apply_failure() {
        let hook = "hook postApply of self failed (exit 2): make restart";
        let journal = journal("apply", true);
        assert_eq!(
            post_apply_error(&Recovery::Resume, Some(&journal), hook.into()),
            format!("vzctl apply --resume completed journal 433a912c. {hook}")
        );
        assert_eq!(post_apply_error(&Recovery::Fresh, None, hook.into()), hook);
        assert_eq!(
            post_apply_error(&Recovery::Supersede, Some(&journal), hook.into()),
            hook
        );
    }

    #[test]
    fn describe_names_cause_and_resumability() {
        let text = journal("apply", false).describe();
        assert!(text.contains("433a912c at ensure_ca_rollout (No space left on device)"));
        assert!(text.contains("not resumable"));
    }
}
