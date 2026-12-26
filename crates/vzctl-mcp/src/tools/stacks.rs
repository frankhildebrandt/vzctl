//! Declarative stacks (`hypernetwork.config.yaml`): registry, validate, diff, apply, down.

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;
use serde_json::json;

use super::params::StackIdParams;
use crate::api::encode_id;
use crate::util::{api_json, api_post_json, api_worker_json, json_pretty};
use crate::VzctlMcp;

#[derive(Debug, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
struct StackApplyParams {
    stack_id: String,
    /// Admin only. Allow destructive replacements shown by stack_diff, including VM disks.
    #[serde(default)]
    force: bool,
    /// Admin only. Resume the saved operation, which can include a purge.
    #[serde(default)]
    resume: bool,
    /// Abort an incomplete apply journal.
    #[serde(default)]
    abort: bool,
    /// Journal id from stack_diff. Pin the operation when resuming or aborting.
    journal_id: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct StackRegisterParams {
    /// Absolute path of the stack directory containing hypernetwork.config.yaml.
    path: String,
    /// Optional registry name (defaults to the directory basename).
    name: Option<String>,
}

impl VzctlMcp {
    fn stack_post(
        &self,
        stack_id: &str,
        action: &str,
        body: serde_json::Value,
    ) -> Result<String, String> {
        let path = format!("/v1/stacks/{}/{action}", encode_id(stack_id));
        api_post_json(&self.api, &path, Some(&body))
    }
}

#[tool_router(router = stacks_router, vis = "pub(crate)")]
impl VzctlMcp {
    #[tool(
        description = "List registered hypernetwork stacks.",
        annotations(read_only_hint = true)
    )]
    fn stack_list(&self) -> Result<String, String> {
        if let Some(stack) = &self.project {
            return Ok(json_pretty(&json!({"stacks": [{
                "id": stack.target.stack_id, "path": stack.target.path, "project": stack.target.project,
                "name": stack.name, "openedAt": stack.opened_at,
            }]})));
        }
        api_json(&self.api, "/v1/stacks")
    }

    #[tool(
        description = "Stack status bundle including probes, OIDC and ingress health, desired vs actual state, VMs and jobs.",
        annotations(read_only_hint = true)
    )]
    pub(crate) fn stack_status(
        &self,
        Parameters(StackIdParams { stack_id }): Parameters<StackIdParams>,
    ) -> Result<String, String> {
        if self.project.is_some() {
            return Ok(json_pretty(&self.status_bundle(&stack_id)?));
        }
        api_json(
            &self.api,
            &format!("/v1/stacks/{}/status", encode_id(&stack_id)),
        )
    }

    #[tool(
        description = "Validate stack hypernetwork.config.yaml (schema + semantics, no mutation).",
        annotations(read_only_hint = true)
    )]
    fn stack_validate(
        &self,
        Parameters(StackIdParams { stack_id }): Parameters<StackIdParams>,
    ) -> Result<String, String> {
        if let Some(stack) = &self.project {
            let path = format!("/v1/stacks/{}/validate", encode_id(&stack_id));
            let result = self.api.post_json(&path, Some(&json!({})))?;
            let config = &result["config"];
            if result["status"] != "ok"
                || config["project"] != stack.target.project
                || config["name"].as_str().is_none_or(|name| {
                    format!("{}:{name}", stack.target.project) != stack.target.apply_id
                })
            {
                return Err("stack validation unavailable".into());
            }
            return Ok(json_pretty(
                &json!({"status":"ok", "command":"validate", "exit_code":0,
                "config":{"project":stack.target.project, "name":config["name"]}}),
            ));
        }
        self.stack_post(&stack_id, "validate", json!({}))
    }

    #[tool(
        description = "Diff desired (YAML) vs actual runtime state without mutating anything. Run before stack_apply.",
        annotations(read_only_hint = true)
    )]
    fn stack_diff(
        &self,
        Parameters(StackIdParams { stack_id }): Parameters<StackIdParams>,
    ) -> Result<String, String> {
        if let Some(stack) = &self.project {
            let path = format!("/v1/stacks/{}/diff", encode_id(&stack_id));
            let result = self.api.diagnostic_json(&path)?;
            if result["status"] != "ok" || result["stack_id"] != stack.target.apply_id {
                return Err("stack diff unavailable".into());
            }
            // Resource budgets include host capacity and unrelated workloads.
            let mut scoped = crate::project::select(
                &result,
                &["apiVersion", "command", "status", "exit_code", "stack_id"],
            );
            let actions = result["actions"]
                .as_array()
                .ok_or("stack actions unavailable")?;
            scoped["actions"] = json!(actions
                .iter()
                .map(|action| {
                    crate::project::select(action, &["action", "kind", "name", "breaking"])
                })
                .collect::<Vec<_>>());
            scoped["journal"] = json!(result["journal"].as_object().map(|_| {
                crate::project::select(
                    &result["journal"],
                    &[
                        "id",
                        "generation",
                        "step",
                        "status",
                        "mode",
                        "purge",
                        "updated_at",
                        "resumable",
                    ],
                )
            }));
            scoped["summary"] =
                json!({"changed":result["summary"]["changed"], "actions":actions.len()});
            return Ok(json_pretty(&scoped));
        }
        api_worker_json(
            &self.api,
            &format!("/v1/stacks/{}/diff", encode_id(&stack_id)),
        )
    }

    #[tool(
        description = "Register an existing stack directory in the supervisor registry (no files are created).",
        annotations(
            read_only_hint = false,
            destructive_hint = false,
            idempotent_hint = true
        )
    )]
    fn stack_register(
        &self,
        Parameters(StackRegisterParams { path, name }): Parameters<StackRegisterParams>,
    ) -> Result<String, String> {
        api_post_json(
            &self.api,
            "/v1/stacks",
            Some(&json!({ "path": path, "name": name })),
        )
    }

    #[tool(
        description = "Reconcile a stack after stack_validate and stack_diff. Force and resume require admin and can delete data. Returns jobId — poll job_status.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    fn stack_apply(
        &self,
        Parameters(StackApplyParams {
            stack_id,
            force,
            resume,
            abort,
            journal_id,
        }): Parameters<StackApplyParams>,
    ) -> Result<String, String> {
        if resume && abort {
            return Err("select either resume or abort".into());
        }
        let mut body = json!({ "force": force, "resume": resume, "abort": abort });
        if let Some(id) = journal_id {
            if !(resume || abort) || id.trim().is_empty() {
                return Err("journal_id needs a nonempty id and either resume or abort".into());
            }
            body["journalId"] = json!(id);
            // Older supervisors can ignore unknown /apply fields. Never
            // downgrade a confirmed recovery to an unpinned request.
            return self.stack_post(&stack_id, "recover", body);
        }
        self.stack_post(&stack_id, "apply", body)
    }

    #[tool(
        description = "Stop all stack VMs gracefully and keep their disks. Returns jobId — poll job_status.",
        annotations(
            read_only_hint = false,
            destructive_hint = false,
            idempotent_hint = true
        )
    )]
    fn stack_down(
        &self,
        Parameters(StackIdParams { stack_id }): Parameters<StackIdParams>,
    ) -> Result<String, String> {
        self.stack_post(&stack_id, "down", json!({ "purge": false }))
    }

    #[tool(
        description = "Remove a stack: hard-stop and delete all its VMs and disks (down --purge). Irreversible data loss. Returns jobId.",
        annotations(read_only_hint = false, destructive_hint = true)
    )]
    fn stack_purge(
        &self,
        Parameters(StackIdParams { stack_id }): Parameters<StackIdParams>,
    ) -> Result<String, String> {
        self.stack_post(&stack_id, "down", json!({ "purge": true }))
    }
}
