//! MCP tool groups. Each module contributes one router; [`all`] merges them.
//!
//! Tool annotations double as the scope source of truth (see `crate::scope`):
//! `read_only_hint = true` → read, `destructive_hint = false` → control,
//! everything else → admin.

mod containers;
mod debug;
mod generic;
mod guest;
mod host;
mod images;
mod jobs;
mod params;
mod service_logs;
mod services;
mod stack_debug;
mod stack_events;
mod stack_workloads;
mod stacks;
mod systemd;
mod vm_diagnostics;
mod vms;

use crate::VzctlMcp;
#[cfg(test)]
pub(crate) use params::StackIdParams;
use rmcp::handler::server::router::tool::ToolRouter;

/// Builds the router with every vzctl tool.
pub(crate) fn all() -> ToolRouter<VzctlMcp> {
    VzctlMcp::host_router()
        + VzctlMcp::services_router()
        + VzctlMcp::service_logs_router()
        + VzctlMcp::vms_router()
        + VzctlMcp::vm_diagnostics_router()
        + VzctlMcp::guest_router()
        + VzctlMcp::systemd_router()
        + VzctlMcp::stacks_router()
        + VzctlMcp::stack_debug_router()
        + VzctlMcp::stack_events_router()
        + VzctlMcp::stack_workloads_router()
        + VzctlMcp::jobs_router()
        + VzctlMcp::images_router()
        + VzctlMcp::containers_router()
        + VzctlMcp::debug_router()
        + VzctlMcp::generic_router()
}
