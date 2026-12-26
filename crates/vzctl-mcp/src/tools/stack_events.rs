//! A bounded sample of live, positively attributed supervisor events.
//! No host events, raw paths, error text or arbitrary event payloads.

use crate::logs::diagnostic_text;
use crate::util::json_pretty;
use crate::VzctlMcp;
use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::Duration;
use vzctl_mcp_auth::StackAccess;

#[derive(Debug, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
struct EventParams {
    /// Registry ID from stack_list.
    stack_id: String,
    /// Observation window in milliseconds (1 to 5000, default 1000).
    timeout_ms: Option<u64>,
}

fn event(stack: &StackAccess, jobs: &[Value], raw: &Value) -> Option<Value> {
    let kind = raw["type"].as_str()?;
    let timestamp = raw["ts"].as_str()?;
    let data = &raw["data"];
    let target = &stack.target;
    let vm = data["vm_id"]
        .as_str()
        .is_some_and(|id| stack.vm_ids.contains(id));
    let apply = data["stack_id"] == target.apply_id;
    let registry = data["stackId"] == target.stack_id;
    if raw["v"] != 1
        || data.get("vm_id").is_some() && !vm
        || data.get("stack_id").is_some() && !apply
        || data.get("stackId").is_some() && !registry
        || data.get("project").is_some_and(|p| p != &target.project)
        || data
            .get("projectId")
            .is_some_and(|id| id != &target.stack_id)
        || data
            .get("registrationId")
            .is_some_and(|id| id != &target.registration_id)
        || data
            .get("projectPath")
            .is_some_and(|path| path != &target.path)
        || data
            .get("jobId")
            .is_some_and(|id| !jobs.iter().any(|job| job["jobId"] == *id))
    {
        return None;
    }
    let keys: &[&str] = match kind {
        "vm.state" | "vm.clock_corrected" | "vm.systemd.unit" if vm => &[
            "vm_id",
            "state",
            "unit",
            "unit_type",
            "active",
            "sub",
            "action",
            "offset_ms",
        ],
        "apply.started" | "apply.step" | "apply.finished" | "apply.failed" if apply => &[
            "stack_id",
            "invocation_id",
            "mode",
            "generation",
            "step",
            "status",
            "exit_code",
        ],
        "stack.registry.changed"
        | "stack.sources.status_changed"
        | "stack.sources.update_available"
        | "stack.sources.update_finished"
        | "stack.sources.pending_cleared"
            if registry =>
        {
            &["stackId", "change", "jobId", "result"]
        }
        _ => return None,
    };
    let mut scoped = json!({});
    for &key in keys {
        scoped[key] = match &data[key] {
            Value::String(text) => json!(diagnostic_text(text)),
            Value::Number(_) | Value::Bool(_) => data[key].clone(),
            _ => continue,
        };
    }
    Some(json!({"v":1, "ts":timestamp, "type":kind, "data":scoped}))
}

#[tool_router(router = stack_events_router, vis = "pub(crate)")]
impl VzctlMcp {
    #[tool(
        description = "Observe up to 64 new VM, apply and registry events belonging to one registered stack. No replay. Unattributed events are omitted.",
        annotations(read_only_hint = true)
    )]
    async fn stack_events(
        &self,
        Parameters(EventParams {
            stack_id,
            timeout_ms,
        }): Parameters<EventParams>,
    ) -> Result<String, String> {
        let timeout = timeout_ms.unwrap_or(1000);
        if !(1..=5000).contains(&timeout) {
            return Err("timeout_ms must be between 1 and 5000".into());
        }
        let mut view = self.clone();
        tokio::task::spawn_blocking(move || {
            let stack = match &view.project {
                Some(stack) => stack.clone(),
                None => {
                    Arc::new(StackAccess::resolve(&view.api, &stack_id).map_err(|e| e.to_string())?)
                }
            };
            let raw = view.api.event_window(Duration::from_millis(timeout))?;
            view.project = Some(stack.clone());
            let jobs = if raw.iter().any(|row| row["data"].get("jobId").is_some()) {
                view.recent_jobs(Some(&stack_id)).unwrap_or_default()
            } else {
                Vec::new()
            };
            let events: Vec<_> = raw
                .iter()
                .filter_map(|row| event(&stack, &jobs, row))
                .take(64)
                .collect();
            Ok(json_pretty(&json!({"events": events})))
        })
        .await
        .map_err(|_| "supervisor event task failed")?
    }
}
