//! Guest systemd units via the guest agent (`systemd` capability).

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;

use super::params::VmIdParams;
use crate::api::encode_id;
use crate::util::api_post_json;
use crate::VzctlMcp;

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct SystemdUnitParams {
    vm_id: String,
    /// Unit name, e.g. `nginx.service`.
    unit: String,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct SystemdListParams {
    vm_id: String,
    /// Unit type filter, e.g. `service`.
    #[serde(default)]
    unit_type: Option<String>,
    /// Include inactive units.
    #[serde(default)]
    all: Option<bool>,
}

impl VzctlMcp {
    fn unit_action(&self, vm_id: &str, unit: &str, action: &str) -> Result<String, String> {
        let path = format!(
            "/v1/vms/{}/systemd/units/{}/{action}",
            encode_id(vm_id),
            encode_id(unit)
        );
        api_post_json(&self.api, &path, None)
    }
}

#[tool_router(router = systemd_router, vis = "pub(crate)")]
impl VzctlMcp {
    #[tool(
        description = "Guest systemd capability and availability.",
        annotations(read_only_hint = true)
    )]
    fn systemd_status(
        &self,
        Parameters(VmIdParams { vm_id }): Parameters<VmIdParams>,
    ) -> Result<String, String> {
        self.vm_agent_read(
            &vm_id,
            &format!("/v1/vms/{}/systemd", encode_id(&vm_id)),
            &["available", "version"],
        )
    }

    #[tool(
        description = "List systemd units in a VM.",
        annotations(read_only_hint = true)
    )]
    fn systemd_list_units(
        &self,
        Parameters(SystemdListParams {
            vm_id,
            unit_type,
            all,
        }): Parameters<SystemdListParams>,
    ) -> Result<String, String> {
        let mut query = Vec::new();
        if let Some(value) = unit_type {
            query.push(format!("type={}", encode_id(&value)));
        }
        if let Some(value) = all {
            query.push(format!("all={value}"));
        }
        let mut path = format!("/v1/vms/{}/systemd/units", encode_id(&vm_id));
        if !query.is_empty() {
            path.push('?');
            path.push_str(&query.join("&"));
        }
        self.vm_agent_read(&vm_id, &path, &["units"])
    }

    #[tool(
        description = "Start a systemd unit in a VM.",
        annotations(
            read_only_hint = false,
            destructive_hint = false,
            idempotent_hint = true
        )
    )]
    fn systemd_start_unit(
        &self,
        Parameters(SystemdUnitParams { vm_id, unit }): Parameters<SystemdUnitParams>,
    ) -> Result<String, String> {
        self.unit_action(&vm_id, &unit, "start")
    }

    #[tool(
        description = "Stop a systemd unit in a VM.",
        annotations(
            read_only_hint = false,
            destructive_hint = false,
            idempotent_hint = true
        )
    )]
    fn systemd_stop_unit(
        &self,
        Parameters(SystemdUnitParams { vm_id, unit }): Parameters<SystemdUnitParams>,
    ) -> Result<String, String> {
        self.unit_action(&vm_id, &unit, "stop")
    }

    #[tool(
        description = "Restart a systemd unit in a VM.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    fn systemd_restart_unit(
        &self,
        Parameters(SystemdUnitParams { vm_id, unit }): Parameters<SystemdUnitParams>,
    ) -> Result<String, String> {
        self.unit_action(&vm_id, &unit, "restart")
    }
}
