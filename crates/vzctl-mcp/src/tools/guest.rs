//! Guest access: one-shot exec, serial logs and agent-published HTTP services.

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;
use serde_json::Value;

use super::params::VmIdParams;
use crate::api::encode_id;
use crate::util::{api_json, json_pretty};
use crate::VzctlMcp;

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct VmExecParams {
    vm_id: String,
    /// argv passed to the guest process (no shell).
    command: Vec<String>,
    #[serde(default = "default_exec_timeout")]
    timeout_ms: u64,
    cwd: Option<String>,
    /// Environment entries as `KEY=VALUE`.
    #[serde(default)]
    env: Vec<String>,
}

fn default_exec_timeout() -> u64 {
    30_000
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct VmLogsParams {
    vm_id: String,
    #[serde(default = "default_log_tail")]
    tail: u32,
}

fn default_log_tail() -> u32 {
    200
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct GuestServiceRequestParams {
    vm_id: String,
    /// Guest publisher name from `guest_services_list`.
    service: String,
    /// Root-relative API path, e.g. `/api/status`.
    path: String,
    /// GET (default), POST or DELETE.
    #[serde(default)]
    method: String,
    #[serde(default)]
    body: Option<Value>,
}

fn parse_env_pairs(pairs: &[String]) -> Result<Vec<(&str, &str)>, String> {
    pairs
        .iter()
        .map(|pair| {
            pair.split_once('=')
                .filter(|(key, _)| !key.is_empty())
                .ok_or_else(|| format!("env entry must be KEY=VALUE, got {pair:?}"))
        })
        .collect()
}

#[tool_router(router = guest_router, vis = "pub(crate)")]
impl VzctlMcp {
    #[tool(
        description = "Run a one-shot command in a VM via guest agent (argv array, no shell). Wrap in [\"sh\",\"-c\",\"…\"] when a shell is needed.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    fn vm_exec(
        &self,
        Parameters(VmExecParams {
            vm_id,
            command,
            timeout_ms,
            cwd,
            env,
        }): Parameters<VmExecParams>,
    ) -> Result<String, String> {
        if command.is_empty() {
            return Err("command must not be empty".into());
        }
        let env_pairs = parse_env_pairs(&env)?;
        let result = self
            .cli
            .vm_exec(&vm_id, &command, timeout_ms, cwd.as_deref(), &env_pairs)?;
        Ok(json_pretty(&result))
    }

    #[tool(
        description = "Tail VM serial console log.",
        annotations(read_only_hint = true)
    )]
    fn vm_logs(
        &self,
        Parameters(VmLogsParams { vm_id, tail }): Parameters<VmLogsParams>,
    ) -> Result<String, String> {
        Ok(json_pretty(&self.cli.vm_logs(&vm_id, Some(tail))?))
    }

    #[tool(
        description = "List guest HTTP publishers exposed by the agent (iwatch, etc.).",
        annotations(read_only_hint = true)
    )]
    fn guest_services_list(
        &self,
        Parameters(VmIdParams { vm_id }): Parameters<VmIdParams>,
    ) -> Result<String, String> {
        api_json(
            &self.api,
            &format!("/v1/vms/{}/guest-services", encode_id(&vm_id)),
        )
    }

    #[tool(
        description = "HTTP request to a guest publisher API (proxied via supervisor REST).",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    fn guest_service_request(
        &self,
        Parameters(GuestServiceRequestParams {
            vm_id,
            service,
            path,
            method,
            body,
        }): Parameters<GuestServiceRequestParams>,
    ) -> Result<String, String> {
        if !path.starts_with('/') {
            return Err("path must be root-relative, e.g. /api/status".into());
        }
        let api_path = format!(
            "/v1/vms/{}/guest-services/{}{}",
            encode_id(&vm_id),
            encode_id(&service),
            path
        );
        let response = match method.to_ascii_uppercase().as_str() {
            "" | "GET" => self.api.get(&api_path)?,
            "POST" => self.api.post(&api_path, body.as_ref())?,
            "DELETE" => self.api.delete(&api_path)?,
            other => {
                return Err(format!(
                    "unsupported method {other}; use GET, POST, or DELETE"
                ))
            }
        };
        Ok(format!(
            "HTTP {}\n{}",
            response.status,
            response.body.trim()
        ))
    }
}
