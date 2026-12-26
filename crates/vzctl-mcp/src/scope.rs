//! Maps tools to required scopes and resolves the caller's scope per request.

use crate::{ApiClient, VzctlMcp};
use rmcp::{model::Tool, service::RequestContext, RoleServer};
use std::sync::Arc;
pub(crate) use vzctl_mcp_auth::Scope;
use vzctl_mcp_auth::{StackAccess, TokenRecord, TokenStore};

/// Non-destructive tools that still act on the host and therefore need `admin`.
const ADMIN_OVERRIDES: &[&str] = &["services_start"];

/// A forced apply can replace disks. Resume inherits the journal's operation,
/// including a previously approved purge, even if the request omits force.
pub(crate) fn admin_options(tool: &str) -> &'static [&'static str] {
    match tool {
        "stack_apply" => &["force", "resume"],
        _ => &[],
    }
}

/// Describe only the options this token can use. Authorization is enforced
/// separately on every call, including calls made without tools/list.
pub(crate) fn scoped_tool(mut tool: Tool, caller: &Caller) -> Option<Tool> {
    let scope = caller.scope;
    if !caller.allows(&tool) {
        return None;
    }
    let restricted = admin_options(&tool.name);
    if !restricted.is_empty() {
        if scope == Scope::Admin {
            if let Some(annotations) = &mut tool.annotations {
                annotations.destructive_hint = Some(true);
            }
        } else if let Some(properties) = std::sync::Arc::make_mut(&mut tool.input_schema)
            .get_mut("properties")
            .and_then(serde_json::Value::as_object_mut)
        {
            for key in restricted {
                properties.remove(*key);
            }
        }
    }
    Some(tool)
}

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

#[derive(Clone)]
pub(crate) struct Caller {
    pub scope: Scope,
    pub project: Option<Arc<StackAccess>>,
    guard: Option<(TokenStore, TokenRecord)>,
}

impl Caller {
    pub fn from_token(store: TokenStore, token: TokenRecord, api: &ApiClient) -> Option<Self> {
        let project = if let Some(target) = &token.target {
            let current = StackAccess::resolve(api, &target.stack_id).ok()?;
            if &current.target != target || !store.is_current(&token).ok()? {
                return None;
            }
            Some(Arc::new(current))
        } else {
            None
        };
        Some(Self {
            scope: token.scope,
            project,
            guard: token.restricted().then_some((store, token)),
        })
    }

    pub fn allows(&self, tool: &Tool) -> bool {
        self.scope.allows(required_scope(tool))
            && (self.project.is_none() || crate::project::rule(&tool.name).is_some())
    }

    /// Do not release an in-flight response after removal, reassignment, a VM
    /// membership change, revocation or expiry, including a bounded SSE read.
    pub async fn still_current(self, api: ApiClient) -> bool {
        let Some((store, token)) = self.guard else {
            return true;
        };
        tokio::task::spawn_blocking(move || {
            if let Some(previous) = self.project {
                let Ok(current) = StackAccess::resolve(&api, &previous.target.stack_id) else {
                    return false;
                };
                if current.target != previous.target || current.vm_ids != previous.vm_ids {
                    return false;
                }
            }
            store.is_current(&token).unwrap_or(false)
        })
        .await
        .unwrap_or(false)
    }
}

impl VzctlMcp {
    pub(crate) fn caller(&self, context: &RequestContext<RoleServer>) -> Option<Caller> {
        if !self.http {
            return Some(Caller {
                scope: Scope::Admin,
                project: None,
                guard: None,
            });
        }
        context
            .extensions
            .get::<http::request::Parts>()?
            .extensions
            .get::<Caller>()
            .cloned()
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
