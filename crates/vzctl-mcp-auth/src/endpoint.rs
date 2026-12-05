//! Shared defaults for the MCP HTTP endpoint.

/// Default loopback listen address of the `com.vzctl.mcp` LaunchAgent.
pub const DEFAULT_LISTEN: &str = "127.0.0.1:7319";

/// launchd label of the MCP HTTP service.
pub const SERVICE_LABEL: &str = "com.vzctl.mcp";

/// Newest MCP protocol revision served by `vzctl-mcp`.
pub const PROTOCOL_VERSION: &str = "2026-07-28";

/// Returns the listen address from `VZCTL_MCP_LISTEN`, falling back to [`DEFAULT_LISTEN`].
pub fn listen_address() -> String {
    std::env::var("VZCTL_MCP_LISTEN")
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| DEFAULT_LISTEN.to_string())
}

/// Returns the Streamable HTTP endpoint URL for a listen address.
pub fn endpoint_url(listen: &str) -> String {
    format!("http://{listen}/mcp")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn endpoint_url_appends_mcp_path() {
        assert_eq!(endpoint_url(DEFAULT_LISTEN), "http://127.0.0.1:7319/mcp");
    }
}
