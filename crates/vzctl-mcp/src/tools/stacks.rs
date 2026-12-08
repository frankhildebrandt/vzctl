//! Declarative stacks (`hypernetwork.config.yaml`): registry, validate, diff, apply, down.

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;
use serde_json::json;

use super::params::StackIdParams;
use crate::api::encode_id;
use crate::util::{api_json, api_post_json};
use crate::VzctlMcp;

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct StackApplyParams {
    stack_id: String,
    /// Re-run steps even when the journal says they are done.
    #[serde(default)]
    force: bool,
    /// Resume an incomplete apply journal.
    #[serde(default)]
    resume: bool,
    /// Abort an incomplete apply journal.
    #[serde(default)]
    abort: bool,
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
        api_json(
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
        description = "Apply stack desired state (create/reconcile). Returns jobId — poll job_status.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    fn stack_apply(
        &self,
        Parameters(StackApplyParams {
            stack_id,
            force,
            resume,
            abort,
        }): Parameters<StackApplyParams>,
    ) -> Result<String, String> {
        let body = json!({ "force": force, "resume": resume, "abort": abort });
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
