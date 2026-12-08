//! `vzctl doctor` check for managed Docker contexts.
use super::context::{context_name, context_ping};
use super::default_vm;
use super::exec::docker_binary_available;
use super::transport;
use serde_json::{json, Value as JsonValue};
use std::fs;
use std::path::Path;

#[derive(Debug)]
pub(crate) struct DoctorDockerCheck {
    pub(crate) id: &'static str,
    pub(crate) ok: bool,
    pub(crate) message: String,
    pub(crate) details: JsonValue,
}

/// Pings every managed Docker context whose project Docker VM runs.
///
/// Stopped projects are a normal state: their contexts are listed as
/// `stopped` and never turn the check into a warning. Without a supervisor
/// inventory every context is pinged.
pub(crate) fn doctor_check(state_dir: &Path) -> DoctorDockerCheck {
    if !docker_binary_available() {
        return DoctorDockerCheck {
            id: "docker.cli",
            ok: false,
            message: "docker CLI not found on PATH".into(),
            details: json!({ "available": false }),
        };
    }
    let projects = state_dir.join("projects");
    let Ok(entries) = fs::read_dir(&projects) else {
        return DoctorDockerCheck {
            id: "docker.context",
            ok: true,
            message: "no managed docker contexts".into(),
            details: json!({ "contexts": [] }),
        };
    };
    let mut contexts = Vec::new();
    let mut stopped = Vec::new();
    let mut failed = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let project = name.to_string_lossy();
        let docker_dir = entry.path().join("docker");
        if !docker_dir.join("id_ed25519").exists() {
            continue;
        }
        let context = context_name(&project);
        if transport::docker_vm_running(&project, state_dir) == Some(false) {
            stopped.push(context);
            continue;
        }
        contexts.push(context.clone());
        if let Err(error) = context_ping(&project) {
            failed.push(json!({ "context": context, "error": error }));
        }
    }
    let details = json!({ "contexts": contexts, "stopped": stopped });
    if failed.is_empty() {
        DoctorDockerCheck {
            id: "docker.context",
            ok: true,
            message: docker_context_summary(contexts.len(), stopped.len()),
            details,
        }
    } else {
        let mut details = details;
        details["failures"] = json!(failed);
        DoctorDockerCheck {
            id: "docker.context",
            ok: false,
            message: format!("{} docker context(s) unreachable", failed.len()),
            details,
        }
    }
}

/// Warns when the reserved project `default` holds VMs besides
/// `default/docker`. They break nothing, but belong to the default Docker VM's
/// namespace and should move to their own project.
pub(crate) fn default_project_check(state_dir: &Path) -> DoctorDockerCheck {
    let socket = state_dir.join("vz.sock");
    let Ok(inventory) = crate::vm::supervisor_rpc_deadline(&socket, "vm.list", json!({}), 3) else {
        return DoctorDockerCheck {
            id: "docker.default_project",
            ok: true,
            message: "skipped (supervisor unavailable)".into(),
            details: json!({ "foreign": [] }),
        };
    };
    let foreign = default_vm::foreign_vms(&inventory);
    DoctorDockerCheck {
        id: "docker.default_project",
        ok: foreign.is_empty(),
        message: if foreign.is_empty() {
            format!(
                "project `{}` holds only the default Docker VM",
                default_vm::PROJECT
            )
        } else {
            format!(
                "project `{}` is reserved for the default Docker VM; move {} VM(s) to another project",
                default_vm::PROJECT,
                foreign.len()
            )
        },
        details: json!({ "foreign": foreign }),
    }
}

fn docker_context_summary(reachable: usize, stopped: usize) -> String {
    match (reachable, stopped) {
        (0, 0) => "no managed docker contexts".into(),
        (reachable, 0) => format!("{reachable} docker context(s) reachable"),
        (0, stopped) => format!("{stopped} docker context(s) skipped (project stopped)"),
        (reachable, stopped) => {
            format!("{reachable} docker context(s) reachable, {stopped} skipped (project stopped)")
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn docker_context_summary_keeps_stopped_projects_neutral() {
        assert_eq!(docker_context_summary(0, 0), "no managed docker contexts");
        assert_eq!(
            docker_context_summary(2, 0),
            "2 docker context(s) reachable"
        );
        assert_eq!(
            docker_context_summary(0, 2),
            "2 docker context(s) skipped (project stopped)"
        );
        assert_eq!(
            docker_context_summary(1, 1),
            "1 docker context(s) reachable, 1 skipped (project stopped)"
        );
    }
}
