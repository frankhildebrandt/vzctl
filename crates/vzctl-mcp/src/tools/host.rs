//! Host-level read tools: health, doctor, DNS, ports, networks, OIDC, diagnostics.

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;

use super::params::StackPathParams;
use crate::util::{api_json, json_pretty};
use crate::VzctlMcp;

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct KubernetesStatusParams {
    /// Local stack directory containing hypernetwork.config.yaml.
    stack_path: String,
    /// Optional cluster name from spec.kubernetes.clusters.
    cluster: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct DiagnoseParams {
    /// Optional stack directory. Enables bounded controller and Kubernetes status collection.
    #[serde(default)]
    stack_path: Option<String>,
}

#[tool_router(router = host_router, vis = "pub(crate)")]
impl VzctlMcp {
    #[tool(
        description = "Read the native macOS app's current session errors, newest first. Requires local session sharing in Settings > MCP. Up to 100 sanitized reports, no raw requests or responses.",
        annotations(read_only_hint = true)
    )]
    fn app_session_errors(&self) -> Result<String, String> {
        let entries = crate::logs::session_reports()
            .map_err(|_| "Session errors unavailable. Open the macOS app and enable session sharing under Settings > MCP.")?;
        Ok(json_pretty(&serde_json::json!({ "entries": entries })))
    }

    #[tool(
        description = "Run vzctl doctor health report (host + stack checks).",
        annotations(read_only_hint = true)
    )]
    fn doctor(&self) -> Result<String, String> {
        api_json(&self.api, "/v1/doctor")
    }

    #[tool(
        description = "Supervisor health including network resilience state.",
        annotations(read_only_hint = true)
    )]
    fn health(&self) -> Result<String, String> {
        api_json(&self.api, "/v1/health")
    }

    #[tool(
        description = "Supervisor and API version.",
        annotations(read_only_hint = true)
    )]
    fn version(&self) -> Result<String, String> {
        api_json(&self.api, "/v1/version")
    }

    #[tool(
        description = "DNS subsystem status (vz-edge listener, bind helper).",
        annotations(read_only_hint = true)
    )]
    fn dns_status(&self) -> Result<String, String> {
        api_json(&self.api, "/v1/dns/status")
    }

    #[tool(
        description = "List active host port forwards (127.0.0.1).",
        annotations(read_only_hint = true)
    )]
    fn port_list(&self) -> Result<String, String> {
        api_json(&self.api, "/v1/ports")
    }

    #[tool(
        description = "Network snapshot: hypernetworks, CIDRs and VM attachments.",
        annotations(read_only_hint = true)
    )]
    fn net_list(&self) -> Result<String, String> {
        api_json(&self.api, "/v1/nets")
    }

    #[tool(
        description = "Host OIDC uplink and project IdP status.",
        annotations(read_only_hint = true)
    )]
    fn oidc_status(&self) -> Result<String, String> {
        api_json(&self.api, "/v1/oidc/status")
    }

    #[tool(
        description = "Read controller status, CP registration and allowlisted public binding references. Excludes credentials and raw error messages.",
        annotations(read_only_hint = true)
    )]
    fn controller_status(
        &self,
        Parameters(StackPathParams { stack_path }): Parameters<StackPathParams>,
    ) -> Result<String, String> {
        let mut value = self.cli.controller_status(&stack_path)?;
        if let Some(stack) = &self.project {
            if value["data"]["project"] != stack.target.project {
                return Err("unavailable controller identity".into());
            }
            if let Some(data) = value["data"].as_object_mut() {
                data.remove("supervisor");
            }
        }
        Ok(json_pretty(&value))
    }

    #[tool(
        description = "Read Kubernetes node and managed-manifest status. Never returns kubeconfig, Secrets or raw workload error messages.",
        annotations(read_only_hint = true)
    )]
    fn kubernetes_status(
        &self,
        Parameters(KubernetesStatusParams {
            stack_path,
            cluster,
        }): Parameters<KubernetesStatusParams>,
    ) -> Result<String, String> {
        let value = self
            .cli
            .kubernetes_status(&stack_path, cluster.as_deref())?;
        if self
            .project
            .as_ref()
            .is_some_and(|stack| value["data"]["project"] != stack.target.project)
        {
            return Err("unavailable cluster identity".into());
        }
        Ok(json_pretty(&value))
    }

    #[tool(
        description = "Collect a bounded host/VM/journal report, optionally controller/Kubernetes status for stack_path. Temporary private report is deleted before return. No raw logs, configuration, environment or credentials.",
        annotations(read_only_hint = true)
    )]
    fn diagnose(
        &self,
        Parameters(DiagnoseParams { stack_path }): Parameters<DiagnoseParams>,
    ) -> Result<String, String> {
        Ok(json_pretty(&self.cli.diagnose(stack_path.as_deref())?))
    }
}
