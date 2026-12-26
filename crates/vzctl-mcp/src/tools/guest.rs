//! Guest access: one-shot exec and agent-published HTTP services.

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;
use serde_json::Value;

use super::params::VmIdParams;
use crate::api::encode_id;
use crate::util::json_pretty;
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

/// The path goes verbatim into the HTTP request line, where whitespace or
/// control characters would end it and inject headers.
fn validate_service_path(path: &str) -> Result<(), String> {
    if !path.starts_with('/') {
        return Err("path must be root-relative, e.g. /api/status".into());
    }
    if path.contains(|c: char| c.is_whitespace() || c.is_control()) {
        return Err("path must percent-encode whitespace and control characters".into());
    }
    Ok(())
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
        description = "List guest HTTP publishers exposed by the agent (iwatch, etc.).",
        annotations(read_only_hint = true)
    )]
    fn guest_services_list(
        &self,
        Parameters(VmIdParams { vm_id }): Parameters<VmIdParams>,
    ) -> Result<String, String> {
        self.vm_agent_read(
            &vm_id,
            &format!("/v1/vms/{}/guest-services", encode_id(&vm_id)),
            &["services"],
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
        validate_service_path(&path)?;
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

#[cfg(test)]
mod tests {
    use super::validate_service_path;

    #[test]
    fn service_path_cannot_break_out_of_the_request_line() {
        assert!(validate_service_path("/api/lines?q=a%20b").is_ok());
        for path in ["api", "/a b", "/a HTTP/1.1\r\nX-Injected: 1", "/a\0"] {
            assert!(validate_service_path(path).is_err(), "{path:?}");
        }
    }
}
