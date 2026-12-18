//! Streamable HTTP transport with bearer-token auth (`vzctl-mcp http`).

use std::net::SocketAddr;
use std::sync::Arc;

use axum::{
    extract::{Request, State},
    http::{header, StatusCode},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    Router,
};
use rmcp::transport::streamable_http_server::{
    session::local::LocalSessionManager, StreamableHttpServerConfig, StreamableHttpService,
};
use vzctl_mcp_auth::TokenStore;

use crate::VzctlMcp;

/// Serves MCP on `listen` (loopback only) until SIGINT/SIGTERM.
pub async fn serve(server: VzctlMcp, listen: &str, store: TokenStore) -> anyhow::Result<()> {
    let address: SocketAddr = listen
        .parse()
        .map_err(|error| anyhow::anyhow!("invalid listen address {listen}: {error}"))?;
    anyhow::ensure!(
        address.ip().is_loopback(),
        "refusing non-loopback listen address {address}; vzctl-mcp serves 127.0.0.1/::1 only"
    );
    let listener = tokio::net::TcpListener::bind(address).await?;
    eprintln!(
        "vzctl-mcp: listening on http://{}/mcp",
        listener.local_addr()?
    );
    axum::serve(listener, app(server, store))
        .with_graceful_shutdown(shutdown_signal())
        .await?;
    Ok(())
}

/// Router: `/mcp` behind bearer auth. Host/Origin checks reject DNS rebinding and browsers.
fn app(server: VzctlMcp, store: TokenStore) -> Router {
    let config = StreamableHttpServerConfig::default().enforce_origin_validation();
    let mcp = StreamableHttpService::new(
        move || Ok(server.clone()),
        Arc::new(LocalSessionManager::default()),
        config,
    );
    Router::new()
        .nest_service("/mcp", mcp)
        .layer(middleware::from_fn_with_state(store, authenticate))
}

/// Resolves the bearer token and attaches its scope for `crate::scope::caller_scope`.
async fn authenticate(
    State(store): State<TokenStore>,
    mut request: Request,
    next: Next,
) -> Response {
    let secret = request
        .headers()
        .get(header::AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "))
        .map(str::trim)
        .map(str::to_owned);
    let record = match secret {
        Some(secret) => store.authenticate(&secret).unwrap_or_else(|error| {
            eprintln!("vzctl-mcp: {error}");
            None
        }),
        None => None,
    };
    match record {
        Some(record) => {
            request.extensions_mut().insert(record.scope);
            next.run(request).await
        }
        None => unauthorized(),
    }
}

fn unauthorized() -> Response {
    (
        StatusCode::UNAUTHORIZED,
        [(header::WWW_AUTHENTICATE, "Bearer realm=\"vzctl-mcp\"")],
        "missing or invalid vzctl MCP token; create one with `vzctl mcp token create` or in the app settings\n",
    )
        .into_response()
}

async fn shutdown_signal() {
    let mut terminate = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        .expect("install SIGTERM handler");
    tokio::select! {
        _ = tokio::signal::ctrl_c() => {}
        _ = terminate.recv() => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use vzctl_mcp_auth::Scope;

    async fn spawn(store: TokenStore) -> SocketAddr {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = VzctlMcp::for_test();
        tokio::spawn(async move { axum::serve(listener, app(server, store)).await.unwrap() });
        address
    }

    async fn post(address: SocketAddr, token: Option<&str>) -> (u16, String) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let body = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#;
        let auth = token
            .map(|t| format!("Authorization: Bearer {t}\r\n"))
            .unwrap_or_default();
        let request = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\n{auth}Content-Type: application/json\r\nAccept: application/json, text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
        stream.write_all(request.as_bytes()).await.unwrap();
        let mut raw = Vec::new();
        let _ = tokio::time::timeout(
            std::time::Duration::from_secs(2),
            stream.read_to_end(&mut raw),
        )
        .await;
        let text = String::from_utf8_lossy(&raw).into_owned();
        let status = text
            .split_whitespace()
            .nth(1)
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        (status, text)
    }

    fn store(label: &str) -> TokenStore {
        let dir =
            std::env::temp_dir().join(format!("vzctl-mcp-http-{label}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        TokenStore::new(dir.join("tokens.json"))
    }

    #[tokio::test]
    async fn rejects_missing_and_unknown_tokens() {
        let address = spawn(store("reject")).await;
        assert_eq!(post(address, None).await.0, 401);
        assert_eq!(post(address, Some("vzmcp_nope")).await.0, 401);
    }

    #[tokio::test]
    async fn accepts_valid_token_and_initializes() {
        let tokens = store("accept");
        let issued = tokens.create("test", Scope::Read).unwrap();
        let address = spawn(tokens).await;
        let (status, text) = post(address, Some(&issued.secret)).await;
        assert_eq!(status, 200, "{text}");
        assert!(text.contains("\"serverInfo\""), "{text}");
    }
}
