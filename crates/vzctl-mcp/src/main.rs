// Every unsafe block states its invariant (#87 F56).
#![warn(clippy::undocumented_unsafe_blocks)]
use rmcp::{transport::stdio, ServiceExt};
use vzctl_mcp::VzctlMcp;
use vzctl_mcp_auth::{listen_address, TokenStore};

const USAGE: &str = "usage: vzctl-mcp [stdio]            serve MCP on stdin/stdout (local user, full access)
       vzctl-mcp http [--listen ADDR] serve Streamable HTTP with bearer tokens (default $VZCTL_MCP_LISTEN or 127.0.0.1:7319)
       vzctl-mcp --version";

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        None | Some("stdio") => serve_stdio().await,
        Some("http") => serve_http(parse_listen(&args[1..])?).await,
        Some("--version" | "version") => {
            println!("vzctl-mcp {}", env!("CARGO_PKG_VERSION"));
            Ok(())
        }
        Some("-h" | "--help" | "help") => {
            println!("{USAGE}");
            Ok(())
        }
        Some(other) => anyhow::bail!("unknown argument {other}\n{USAGE}"),
    }
}

/// Serves one client on stdio until it disconnects.
async fn serve_stdio() -> anyhow::Result<()> {
    let server = VzctlMcp::new().map_err(anyhow::Error::msg)?;
    server.serve(stdio()).await?.waiting().await?;
    Ok(())
}

/// Serves Streamable HTTP until SIGTERM (LaunchAgent `com.vzctl.mcp`).
async fn serve_http(listen: String) -> anyhow::Result<()> {
    let server = VzctlMcp::new().map_err(anyhow::Error::msg)?;
    vzctl_mcp::http::serve(server, &listen, TokenStore::open_default()).await
}

fn parse_listen(args: &[String]) -> anyhow::Result<String> {
    match args {
        [] => Ok(listen_address()),
        [flag, value] if flag == "--listen" => Ok(value.clone()),
        _ => anyhow::bail!("{USAGE}"),
    }
}
