//! The allowlist is shared by tools/list and tools/call. No host-wide tool
//! becomes visible just because it has a read-only annotation.

use crate::VzctlMcp;
use rmcp::model::{CallToolRequestParams, Tool};
use serde_json::{json, Value};
use vzctl_mcp_auth::StackAccess;

pub(crate) enum Rule {
    List,
    Stack,
    Path,
    Vm,
    Docker,
    Jobs,
    Job,
}

pub(crate) fn rule(name: &str) -> Option<Rule> {
    Some(match name {
        "stack_list" | "vm_list" => Rule::List,
        "stack_status" | "stack_validate" | "stack_diff" | "stack_debug" | "stack_events" => {
            Rule::Stack
        }
        "controller_status" | "kubernetes_status" => Rule::Path,
        "vm_inspect"
        | "vm_stats"
        | "vm_logs"
        | "vm_log_sources"
        | "vm_disk_usage"
        | "guest_services_list"
        | "systemd_status"
        | "systemd_list_units" => Rule::Vm,
        "docker_ps" | "container_inspect" | "container_logs" | "docker_image_list"
        | "docker_volume_list" => Rule::Docker,
        "job_list" => Rule::Jobs,
        "job_status" | "job_logs" => Rule::Job,
        _ => return None,
    })
}

impl VzctlMcp {
    /// The guest RPC routes select a single VM through the path. Only forward
    /// documented guest fields and reject any conflicting identity hints.
    pub(crate) fn vm_agent_read(
        &self,
        vm_id: &str,
        path: &str,
        fields: &[&str],
    ) -> Result<String, String> {
        let Some(stack) = &self.project else {
            return crate::util::api_json(&self.api, path);
        };
        let data = self.api.diagnostic_json(path)?;
        if !matches_vm(stack, &data, vm_id) || !fields.iter().any(|key| data.get(*key).is_some()) {
            return Err("unavailable VM data".into());
        }
        Ok(crate::util::json_pretty(&select(&data, fields)))
    }

    pub(crate) fn permits_target(&self, tool: &Tool, request: &CallToolRequestParams) -> bool {
        let Some(stack) = &self.project else {
            return true;
        };
        let empty = serde_json::Map::new();
        let args = request.arguments.as_ref().unwrap_or(&empty);
        // Several legacy argument structs ignore additional properties. A
        // misspelled selector must never turn into a broader default.
        let properties = tool
            .input_schema
            .get("properties")
            .and_then(Value::as_object);
        if args
            .keys()
            .any(|key| properties.is_none_or(|fields| !fields.contains_key(key)))
        {
            return false;
        }
        let string = |key: &str| args.get(key).and_then(Value::as_str);
        let target = &stack.target;
        match rule(&tool.name) {
            Some(Rule::List) => args.is_empty(),
            Some(Rule::Stack) => string("stack_id") == Some(&target.stack_id),
            Some(Rule::Path) => string("stack_path") == Some(&target.path),
            Some(Rule::Vm) => string("vm_id").is_some_and(|id| stack.vm_ids.contains(id)),
            Some(Rule::Docker) => string("project") == Some(&target.project),
            Some(Rule::Jobs) => {
                !args.contains_key("stack_id") || string("stack_id") == Some(&target.stack_id)
            }
            Some(Rule::Job) => string("job_id").is_some_and(|id| {
                !id.is_empty()
                    && self
                        .recent_jobs(Some(&target.stack_id))
                        .is_ok_and(|jobs| jobs.iter().any(|job| job["jobId"] == id))
            }),
            None => false,
        }
    }
}

pub(crate) fn matches_vm(stack: &StackAccess, data: &Value, id: &str) -> bool {
    stack.vm_ids.contains(id)
        && data.get("vm_id").is_none_or(|value| value == id)
        && data["summary"].get("vm_id").is_none_or(|value| value == id)
        && data["vm"].get("id").is_none_or(|value| value == id)
        && data
            .get("project")
            .is_none_or(|value| value == &stack.target.project)
}

pub(crate) fn owns_job(stack: &StackAccess, job: &Value) -> bool {
    job["projectId"] == stack.target.stack_id
        && job["registrationId"] == stack.target.registration_id
        && job
            .get("projectPath")
            .is_none_or(|path| path == &stack.target.path)
        && job["jobId"].as_str().is_some_and(|id| !id.is_empty())
}

pub(crate) fn select(value: &Value, fields: &[&str]) -> Value {
    Value::Object(
        fields
            .iter()
            .filter_map(|&key| value.get(key).map(|field| (key.to_owned(), field.clone())))
            .collect(),
    )
}

/// Support both the worker envelope and the supervisor's runtime RPC fallback.
/// Never forward a global count, warning, host path or discovery extension.
pub(crate) fn vm_list(stack: &StackAccess, value: &Value) -> Result<Value, String> {
    let rows = value
        .as_array()
        .or_else(|| value["vms"].as_array())
        .ok_or("VM list unavailable")?;
    let vms: Vec<_> = rows
        .iter()
        .filter_map(|row| {
            let id = row.get("id").or_else(|| row.get("vm_id"))?.as_str()?;
            if !matches_vm(stack, row, id) {
                return None;
            }
            Some(select(
                row,
                &[
                    "id",
                    "vm_id",
                    "state",
                    "roles",
                    "managed-by",
                    "ips",
                    "networks",
                    "graphics",
                    "updated_at",
                ],
            ))
        })
        .collect();
    if value.is_array() {
        return Ok(Value::Array(vms));
    }
    let running = vms
        .iter()
        .filter(|row| matches!(row["state"].as_str(), Some("starting" | "running")))
        .count();
    let mut result = select(value, &["apiVersion", "command", "status", "exit_code"]);
    result["summary"] = json!({"vms": vms.len(), "running": running});
    result["vms"] = Value::Array(vms);
    Ok(result)
}
