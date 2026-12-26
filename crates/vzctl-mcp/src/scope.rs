//! Maps tools to required scopes and resolves the caller's scope per request.

use rmcp::{model::Tool, service::RequestContext, RoleServer};
pub(crate) use vzctl_mcp_auth::Scope;

/// Non-destructive tools that still act on the host and therefore need `admin`.
const ADMIN_OVERRIDES: &[&str] = &["services_start"];

/// Scope a caller needs for `tool`, derived from its annotations.
///
/// `read_only_hint = true` → read; `destructive_hint = false` → control;
/// anything else (including missing annotations, which MCP treats as
/// destructive) → admin. Unknown tools therefore fail closed.
pub(crate) fn required_scope(tool: &Tool) -> Scope {
    if ADMIN_OVERRIDES.contains(&tool.name.as_ref()) {
        return Scope::Admin;
    }
    let annotations = tool.annotations.as_ref();
    if annotations.and_then(|a| a.read_only_hint) == Some(true) {
        Scope::Read
    } else if annotations.and_then(|a| a.destructive_hint) == Some(false) {
        Scope::Control
    } else {
        Scope::Admin
    }
}

/// Scope of the current caller.
///
/// stdio has no HTTP parts and runs as the local user (same trust as the CLI),
/// so it gets `admin`. HTTP requests carry the scope the bearer-auth layer
/// attached; a missing scope yields `None` and denies everything.
pub(crate) fn caller_scope(context: &RequestContext<RoleServer>) -> Option<Scope> {
    match context.extensions.get::<http::request::Parts>() {
        None => Some(Scope::Admin),
        Some(parts) => parts.extensions.get::<Scope>().copied(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scope_of(name: &str) -> Scope {
        let router = crate::tools::all();
        required_scope(
            router
                .get(name)
                .unwrap_or_else(|| panic!("missing tool {name}")),
        )
    }

    #[test]
    fn every_tool_declares_annotations() {
        for tool in crate::tools::all().list_all() {
            assert!(
                tool.annotations.is_some(),
                "{} lacks annotations",
                tool.name
            );
        }
    }

    #[test]
    fn representative_tools_map_to_expected_scopes() {
        for (name, scope) in [
            ("vm_list", Scope::Read),
            ("services_status", Scope::Read),
            ("job_status", Scope::Read),
            ("job_list", Scope::Read),
            ("job_logs", Scope::Read),
            ("service_logs", Scope::Read),
            ("stack_debug", Scope::Read),
            ("app_session_errors", Scope::Read),
            ("docker_default_status", Scope::Read),
            ("vm_disk_usage", Scope::Read),
            ("vm_log_sources", Scope::Read),
            ("vm_logs", Scope::Read),
            ("docker_ps", Scope::Read),
            ("container_logs", Scope::Read),
            ("docker_image_list", Scope::Read),
            ("docker_volume_list", Scope::Read),
            ("vm_start", Scope::Control),
            ("stack_apply", Scope::Control),
            ("stack_container_add", Scope::Control),
            ("stack_compose_add", Scope::Control),
            ("vm_exec", Scope::Control),
            ("services_start", Scope::Admin),
            ("services_restart", Scope::Admin),
            ("vm_delete", Scope::Admin),
            ("container_remove", Scope::Admin),
            ("docker_image_remove", Scope::Admin),
            ("docker_volume_remove", Scope::Admin),
            ("stack_purge", Scope::Admin),
            ("stack_container_remove", Scope::Admin),
            ("stack_compose_remove", Scope::Admin),
            ("vzctl_run", Scope::Admin),
        ] {
            assert_eq!(scope_of(name), scope, "{name}");
        }
    }

    #[test]
    fn unannotated_tools_fail_closed() {
        let tool = Tool::new(
            "mystery",
            "no hints",
            std::sync::Arc::new(Default::default()),
        );
        assert_eq!(required_scope(&tool), Scope::Admin);
    }
}
