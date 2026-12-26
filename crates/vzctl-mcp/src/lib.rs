// Every unsafe block states its invariant (#87 F56).
#![warn(clippy::undocumented_unsafe_blocks)]
//! vzctl MCP server: stdio (local user, full access) and Streamable HTTP with
//! scoped bearer tokens (`vzctl-mcp http`). Serves vzctl tools and skills.

use vzctl_mcp_auth::api;
mod bounded;
mod cli;
mod handler;
pub mod http;
mod logs;
mod operations;
mod project;
mod scope;
mod skills;
mod tools;
mod util;

use std::sync::Arc;

pub use api::{encode_id, ApiClient};
pub use cli::VzctlCli;
use rmcp::handler::server::{router::tool::ToolRouter, skill_catalog::SkillCatalog};

/// MCP server exposing vzctl control, debug, guest exec, services and skills.
#[derive(Clone)]
pub struct VzctlMcp {
    api: ApiClient,
    cli: VzctlCli,
    router: Arc<ToolRouter<VzctlMcp>>,
    skills: Option<Arc<SkillCatalog>>,
    // Only the local transport may run without request credentials.
    http: bool,
    // Set on a per-call clone, never on a session or the shared router.
    project: Option<Arc<vzctl_mcp_auth::StackAccess>>,
}

impl VzctlMcp {
    /// Builds the server from the environment (`VZCTL_API_LISTEN`, `VZCTL_BIN`, `VZCTL_STATE_DIR`).
    pub fn new() -> Result<Self, String> {
        Ok(Self {
            api: ApiClient::from_env()?,
            cli: VzctlCli::from_env(),
            router: Arc::new(tools::all()),
            skills: skills::load_catalog().map(Arc::new),
            http: false,
            project: None,
        })
    }

    #[cfg(test)]
    pub(crate) fn for_test() -> Self {
        Self {
            api: ApiClient::from_listen("tcp:127.0.0.1:9").unwrap(),
            cli: VzctlCli::for_test("/usr/bin/false".into()),
            router: Arc::new(tools::all()),
            skills: None,
            http: false,
            project: None,
        }
    }
}
