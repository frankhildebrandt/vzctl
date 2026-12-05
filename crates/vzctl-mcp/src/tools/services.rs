//! Host system services (LaunchAgents `com.vzctl.net|edge|supervisor`).
//!
//! Calls `vzctl services` so ordering rules (net → edge → supervisor, graceful
//! vz-net stop, VM helper shutdown) stay in one place. The MCP service itself
//! is never a target, so a call can never cut its own connection.

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;
use std::time::Duration;

use crate::VzctlMcp;

/// Upper bound for start/stop/restart: graceful vz-net and helper shutdown can take minutes.
const LIFECYCLE_TIMEOUT: Duration = Duration::from_secs(300);
const STATUS_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Default, Clone, Copy, Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "lowercase")]
enum ServiceTarget {
    /// net, edge and supervisor in dependency order.
    #[default]
    All,
    Net,
    Edge,
    Supervisor,
}

impl ServiceTarget {
    /// CLI target name; `all` maps to `core` so the MCP agent itself is excluded.
    fn cli_name(self) -> &'static str {
        match self {
            ServiceTarget::All => "core",
            ServiceTarget::Net => "net",
            ServiceTarget::Edge => "edge",
            ServiceTarget::Supervisor => "supervisor",
        }
    }
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct ServiceParams {
    /// Service to control: all (default), net, edge or supervisor.
    #[serde(default)]
    service: ServiceTarget,
}

impl VzctlMcp {
    fn services(
        &self,
        action: &str,
        target: Option<ServiceTarget>,
        timeout: Duration,
    ) -> Result<String, String> {
        let mut args = vec!["services".to_string(), action.to_string()];
        if let Some(target) = target {
            args.push(target.cli_name().to_string());
        }
        args.extend(["--format".to_string(), "json".to_string()]);
        self.cli.run_envelope(&args, timeout)
    }
}

#[tool_router(router = services_router, vis = "pub(crate)")]
impl VzctlMcp {
    #[tool(
        description = "Status of the host system services (vz-net, vz-edge, vz-supervisor, MCP): LaunchAgent loaded and socket readiness. Works even when the supervisor is down.",
        annotations(read_only_hint = true)
    )]
    fn services_status(&self) -> Result<String, String> {
        self.services("status", None, STATUS_TIMEOUT)
    }

    #[tool(
        description = "Start host system services in dependency order (net → edge → supervisor). Use when health/doctor report the supervisor or sockets as unreachable.",
        annotations(
            read_only_hint = false,
            destructive_hint = false,
            idempotent_hint = true
        )
    )]
    fn services_start(
        &self,
        Parameters(ServiceParams { service }): Parameters<ServiceParams>,
    ) -> Result<String, String> {
        self.services("start", Some(service), LIFECYCLE_TIMEOUT)
    }

    #[tool(
        description = "Stop host system services gracefully (supervisor → edge → net). Stopping net or all first stops every running VM. Never force-kills vz-net.",
        annotations(
            read_only_hint = false,
            destructive_hint = true,
            idempotent_hint = true
        )
    )]
    fn services_stop(
        &self,
        Parameters(ServiceParams { service }): Parameters<ServiceParams>,
    ) -> Result<String, String> {
        self.services("stop", Some(service), LIFECYCLE_TIMEOUT)
    }

    #[tool(
        description = "Restart host system services (graceful stop, then start in dependency order). Restarting net or all stops running VMs.",
        annotations(read_only_hint = false, destructive_hint = true)
    )]
    fn services_restart(
        &self,
        Parameters(ServiceParams { service }): Parameters<ServiceParams>,
    ) -> Result<String, String> {
        self.services("restart", Some(service), LIFECYCLE_TIMEOUT)
    }
}
