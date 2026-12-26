//! Streamable HTTP transport with bearer-token auth (`vzctl-mcp http`).

use std::collections::HashMap;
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
use tokio::sync::Mutex;
use vzctl_mcp_auth::{TokenRecord, TokenStore};

use crate::{scope::Caller, ApiClient, VzctlMcp};

const SESSION: &str = "mcp-session-id";

struct HttpState {
    api: ApiClient,
    store: TokenStore,
    sessions: Arc<LocalSessionManager>,
    // rmcp's resumable SSE channels belong to the initializing credential.
    // Never let another valid bearer read, continue or delete that session.
    owners: Mutex<HashMap<String, TokenRecord>>,
}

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
fn app(mut server: VzctlMcp, store: TokenStore) -> Router {
    server.http = true;
    let state = Arc::new(HttpState {
        api: server.api.clone(),
        store,
        sessions: Arc::new(LocalSessionManager::default()),
        owners: Mutex::new(HashMap::new()),
    });
    let config = StreamableHttpServerConfig::default().enforce_origin_validation();
    let mcp =
        StreamableHttpService::new(move || Ok(server.clone()), state.sessions.clone(), config);
    Router::new()
        .nest_service("/mcp", mcp)
        .layer(middleware::from_fn_with_state(state, authenticate))
}

/// Authenticate every method, including notifications, SSE resumes and DELETE.
async fn authenticate(
    State(state): State<Arc<HttpState>>,
    mut request: Request,
    next: Next,
) -> Response {
    if request
        .headers()
        .get_all(header::AUTHORIZATION)
        .iter()
        .count()
        != 1
        || request.headers().get_all(SESSION).iter().count() > 1
    {
        return unauthorized();
    }
    let Some(secret) = request
        .headers_mut()
        .remove(header::AUTHORIZATION)
        .as_ref()
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "))
        .map(str::trim)
        .map(str::to_owned)
    else {
        return unauthorized();
    };
    let store = state.store.clone();
    let api = state.api.clone();
    let Ok(Some((record, caller))) = tokio::task::spawn_blocking(move || {
        let token = store.authenticate(&secret).ok()??;
        let caller = Caller::from_token(store, token.clone(), &api)?;
        Some((token, caller))
    })
    .await
    else {
        return unauthorized();
    };
    if let Some(id) = request.headers().get(SESSION) {
        let Ok(id) = id.to_str() else {
            return unauthorized();
        };
        if state.owners.lock().await.get(id) != Some(&record) {
            return unauthorized();
        }
    }
    request.extensions_mut().insert(caller);
    let response = next.run(request).await;
    if let Some(id) = response
        .headers()
        .get(SESSION)
        .and_then(|value| value.to_str().ok())
    {
        let live = state.sessions.sessions.read().await;
        let mut owners = state.owners.lock().await;
        owners.retain(|key, _| live.contains_key(key.as_str()));
        owners.insert(id.to_owned(), record);
    }
    response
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
        request(address, token, "", INIT).await
    }

    const INIT: &str = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#;

    async fn request(
        address: SocketAddr,
        token: Option<&str>,
        headers: &str,
        body: &str,
    ) -> (u16, String) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let auth = token
            .map(|t| format!("Authorization: Bearer {t}\r\n"))
            .unwrap_or_default();
        let request = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\n{auth}{headers}Content-Type: application/json\r\nAccept: application/json, text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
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

    #[tokio::test]
    async fn running_session_checks_owner_expiry_and_revocation_on_each_request() {
        use std::sync::atomic::{AtomicU64, Ordering};
        let now = Arc::new(AtomicU64::new(100));
        let clock = now.clone();
        let tokens = store("session").with_clock(move || clock.load(Ordering::SeqCst));
        let address = spawn(tokens.clone()).await;
        let other = tokens.create("other", Scope::Admin).unwrap();
        for (name, revoke) in [("expires", false), ("revoked", true)] {
            now.store(100, Ordering::SeqCst);
            let key = tokens
                .create_with_limits(name, Scope::Read, None, Some(10))
                .unwrap();
            let (status, response) = post(address, Some(&key.secret)).await;
            assert_eq!(status, 200);
            let session = response
                .lines()
                .find_map(|line| {
                    let (name, value) = line.split_once(':')?;
                    name.eq_ignore_ascii_case(SESSION).then(|| value.trim())
                })
                .unwrap();
            let headers =
                format!("Mcp-Session-Id: {session}\r\nMCP-Protocol-Version: 2025-11-25\r\n");
            let ready = r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#;
            let list = r#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#;
            let modern = "Mcp-Method: tools/list\r\nMCP-Protocol-Version: 2026-07-28\r\n";
            let stateless_list = r#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{
                "io.modelcontextprotocol/protocolVersion":"2026-07-28",
                "io.modelcontextprotocol/clientInfo":{"name":"test","version":"1"},
                "io.modelcontextprotocol/clientCapabilities":{}}}}"#;
            assert_eq!(
                request(address, Some(&key.secret), &headers, ready).await.0,
                202
            );
            assert_eq!(
                request(address, Some(&other.secret), &headers, list)
                    .await
                    .0,
                401
            );
            now.store(109, Ordering::SeqCst);
            let (status, result) = request(address, Some(&key.secret), &headers, list).await;
            assert_eq!(status, 200);
            assert!(result.contains("stack_list") && !result.contains("vm_delete"));
            let (status, result) =
                request(address, Some(&key.secret), modern, stateless_list).await;
            assert_eq!(status, 200);
            assert!(result.contains("stack_list") && !result.contains("vm_delete"));
            if revoke {
                tokens.revoke(&key.record.id).unwrap();
            } else {
                now.store(110, Ordering::SeqCst);
            }
            assert_eq!(
                request(address, Some(&key.secret), &headers, list).await.0,
                401
            );
            assert_eq!(post(address, Some(&key.secret)).await.0, 401);
            assert_eq!(
                request(address, Some(&key.secret), modern, stateless_list)
                    .await
                    .0,
                401
            );
        }
    }
}
