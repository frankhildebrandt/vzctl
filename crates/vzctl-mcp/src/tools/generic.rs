//! Generic `vzctl` passthrough so every CLI command is reachable over MCP.

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;
use std::time::Duration;

use crate::util::json_pretty;
use crate::VzctlMcp;

const DEFAULT_TIMEOUT_S: u64 = 120;
const MAX_TIMEOUT_S: u64 = 900;
/// Commands that need a TTY or stream forever and therefore cannot run headless.
const INTERACTIVE: &[&str] = &["attach", "-it", "-ti", "--interactive", "--tty"];

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct VzctlRunParams {
    /// Arguments after `vzctl`, e.g. ["dns","install-resolver","--format","json"]. Add `--format json` where the command supports it.
    args: Vec<String>,
    /// Timeout in seconds (default 120, max 900).
    timeout_s: Option<u64>,
}

/// Rejects empty or interactive invocations before spawning.
fn check_args(args: &[String]) -> Result<(), String> {
    if args.is_empty() {
        return Err("args must not be empty; try [\"help\"]".into());
    }
    if let Some(flag) = args.iter().find(|arg| INTERACTIVE.contains(&arg.as_str())) {
        return Err(format!(
            "{flag} needs a terminal and is not available over MCP"
        ));
    }
    Ok(())
}

#[tool_router(router = generic_router, vis = "pub(crate)")]
impl VzctlMcp {
    #[tool(
        description = "Run any vzctl CLI command (no stdin/TTY) and return exit code, stdout (parsed JSON when possible) and stderr. Use typed tools first; this covers everything else, e.g. `vzctl help`, dns, certs, net, route, stack scaffolding.",
        annotations(
            read_only_hint = false,
            destructive_hint = true,
            open_world_hint = false
        )
    )]
    fn vzctl_run(
        &self,
        Parameters(VzctlRunParams { args, timeout_s }): Parameters<VzctlRunParams>,
    ) -> Result<String, String> {
        check_args(&args)?;
        let seconds = timeout_s
            .unwrap_or(DEFAULT_TIMEOUT_S)
            .clamp(1, MAX_TIMEOUT_S);
        let output = self.cli.run_bounded(&args, Duration::from_secs(seconds))?;
        let rendered = json_pretty(&output.to_json());
        if output.success() {
            Ok(rendered)
        } else {
            Err(rendered)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_empty_and_interactive_args() {
        assert!(check_args(&[]).is_err());
        assert!(check_args(&["vm".into(), "attach".into(), "web".into()]).is_err());
        assert!(check_args(&["vm".into(), "exec".into(), "-it".into()]).is_err());
        assert!(check_args(&["version".into()]).is_ok());
    }
}
