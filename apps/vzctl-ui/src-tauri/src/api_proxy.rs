//! Supervisor REST client (UDS default or TCP) for Tauri invoke.
//! WebView `fetch` to localhost fails under WKWebView ("Load failed");
//! all UI API traffic goes through `request` / `open_sse` instead.
//!
//! The WebView is untrusted input: method, path and headers are validated
//! before they are written into a raw HTTP/1.1 request (no CR/LF injection,
//! only `/v1/...` paths, no caller-controlled framing headers).

use serde::Serialize;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

const MAX_PATH_BYTES: usize = 8 * 1024;
const MAX_HEADER_VALUE_BYTES: usize = 8 * 1024;
const MAX_RESPONSE_HEADER_BYTES: usize = 64 * 1024;
/// Plain requests may wait for long-running supervisor work (apply, bake).
const REQUEST_READ_TIMEOUT: Duration = Duration::from_secs(300);
const WRITE_TIMEOUT: Duration = Duration::from_secs(30);
/// SSE streams have no server heartbeat; reads poll at this interval so
/// cancellation is noticed, but idle streams are never treated as dead.
const SSE_POLL_INTERVAL: Duration = Duration::from_secs(15);

#[derive(Clone)]
enum Upstream {
    Unix(PathBuf),
    Tcp(String),
}

/// Unix and TCP streams are both `Send`, so the enum is `Send` without any
/// unsafe impl.
pub(crate) enum UpstreamStream {
    Unix(UnixStream),
    Tcp(TcpStream),
}

impl UpstreamStream {
    fn set_read_timeout(&self, timeout: Option<Duration>) {
        let _ = match self {
            Self::Unix(s) => s.set_read_timeout(timeout),
            Self::Tcp(s) => s.set_read_timeout(timeout),
        };
    }
}

impl Read for UpstreamStream {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        match self {
            Self::Unix(s) => s.read(buf),
            Self::Tcp(s) => s.read(buf),
        }
    }
}

impl Write for UpstreamStream {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        match self {
            Self::Unix(s) => s.write(buf),
            Self::Tcp(s) => s.write(buf),
        }
    }

    fn flush(&mut self) -> std::io::Result<()> {
        match self {
            Self::Unix(s) => s.flush(),
            Self::Tcp(s) => s.flush(),
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ApiResponse {
    pub status: u16,
    pub body: String,
    pub content_type: Option<String>,
    pub etag: Option<String>,
}

fn validate_method(method: &str) -> Result<&'static str, String> {
    match method.to_ascii_uppercase().as_str() {
        "GET" => Ok("GET"),
        "HEAD" => Ok("HEAD"),
        "POST" => Ok("POST"),
        "PUT" => Ok("PUT"),
        "PATCH" => Ok("PATCH"),
        "DELETE" => Ok("DELETE"),
        _ => Err(format!("unsupported api method {method:?}")),
    }
}

/// Only supervisor REST v1 paths are proxied. Paths must be origin-form,
/// printable ASCII without whitespace/fragments and without `..` segments.
fn validate_path(path: &str) -> Result<(), String> {
    if path.len() > MAX_PATH_BYTES {
        return Err("api path is too long".into());
    }
    if !path.starts_with("/v1/") {
        return Err("api path must start with /v1/".into());
    }
    if path
        .bytes()
        .any(|b| !(0x21..=0x7e).contains(&b) || b == b'#')
    {
        return Err("api path contains invalid characters".into());
    }
    let path_only = path.split('?').next().unwrap_or(path);
    if path_only.split('/').any(|segment| segment == "..") {
        return Err("api path must not contain .. segments".into());
    }
    Ok(())
}

fn is_header_token(name: &str) -> bool {
    !name.is_empty()
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b))
}

/// Returns the headers to forward. Framing headers are computed by the proxy
/// and silently dropped if the caller supplies them.
fn validate_headers(headers: &[(String, String)]) -> Result<Vec<(String, String)>, String> {
    let mut out = Vec::with_capacity(headers.len());
    for (name, value) in headers {
        if !is_header_token(name) {
            return Err(format!("invalid api header name {name:?}"));
        }
        if value.len() > MAX_HEADER_VALUE_BYTES
            || value.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0)
        {
            return Err(format!("invalid value for api header {name}"));
        }
        let lower = name.to_ascii_lowercase();
        if matches!(
            lower.as_str(),
            "host"
                | "connection"
                | "content-length"
                | "transfer-encoding"
                | "upgrade"
                | "te"
                | "authorization"
        ) {
            continue;
        }
        out.push((name.clone(), value.clone()));
    }
    Ok(out)
}

fn host_header(upstream: &Upstream) -> String {
    match upstream {
        Upstream::Unix(_) => "localhost".to_string(),
        Upstream::Tcp(addr) => addr.split(':').next().unwrap_or("127.0.0.1").to_string(),
    }
}

/// TCP mode (`VZCTL_API_LISTEN=tcp:…`) requires `Authorization: Bearer` with
/// the token the supervisor writes to `$VZCTL_STATE_DIR/api.token` (0600).
/// The UDS transport authenticates via peer UID and sends no token.
fn auth_header(upstream: &Upstream) -> Result<String, String> {
    match upstream {
        Upstream::Unix(_) => Ok(String::new()),
        Upstream::Tcp(_) => {
            let path = crate::terminal::vzctl_state_dir_path().join("api.token");
            let token = std::fs::read_to_string(&path)
                .map_err(|e| format!("read api token {}: {e}", path.display()))?;
            let token = token.trim();
            if token.is_empty() || !token.bytes().all(|b| b.is_ascii_graphic()) {
                return Err(format!("invalid api token in {}", path.display()));
            }
            Ok(format!("Authorization: Bearer {token}\r\n"))
        }
    }
}

fn build_request(
    method: &str,
    path: &str,
    host: &str,
    auth: &str,
    headers: &[(String, String)],
    body: &[u8],
) -> Result<String, String> {
    let method = validate_method(method)?;
    validate_path(path)?;
    let headers = validate_headers(headers)?;
    let mut req =
        format!("{method} {path} HTTP/1.1\r\nHost: {host}\r\n{auth}Connection: close\r\n");
    let mut has_content_type = false;
    for (name, value) in &headers {
        if name.eq_ignore_ascii_case("content-type") {
            has_content_type = true;
        }
        req.push_str(name);
        req.push_str(": ");
        req.push_str(value);
        req.push_str("\r\n");
    }
    if !body.is_empty() {
        req.push_str(&format!("Content-Length: {}\r\n", body.len()));
        if !has_content_type {
            req.push_str("Content-Type: application/json\r\n");
        }
    } else if matches!(method, "POST" | "PUT" | "PATCH") {
        req.push_str("Content-Length: 0\r\n");
    }
    req.push_str("\r\n");
    Ok(req)
}

pub fn request(
    method: &str,
    path: &str,
    headers: &[(String, String)],
    body: Option<&str>,
) -> Result<ApiResponse, String> {
    let upstream = resolve_upstream()?;
    let body_bytes = body.map(str::as_bytes).unwrap_or(b"");
    let auth = auth_header(&upstream)?;
    let req = build_request(
        method,
        path,
        &host_header(&upstream),
        &auth,
        headers,
        body_bytes,
    )?;
    let mut stream = connect_upstream(&upstream)?;
    stream.set_read_timeout(Some(REQUEST_READ_TIMEOUT));

    stream
        .write_all(req.as_bytes())
        .map_err(|e| format!("api write headers: {e}"))?;
    if !body_bytes.is_empty() {
        stream
            .write_all(body_bytes)
            .map_err(|e| format!("api write body: {e}"))?;
    }
    let _ = stream.flush();

    let mut raw = Vec::new();
    stream
        .read_to_end(&mut raw)
        .map_err(|e| format!("api read: {e}"))?;
    parse_http_response(&raw, method.eq_ignore_ascii_case("HEAD"))
}

/// Read adapter for SSE: read timeouts are idle polls, not failures. When
/// `cancelled` is set, the next idle poll reports EOF.
struct PollingReader {
    inner: UpstreamStream,
    cancelled: Option<Arc<AtomicBool>>,
}

impl Read for PollingReader {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        loop {
            if self
                .cancelled
                .as_ref()
                .is_some_and(|flag| flag.load(Ordering::Relaxed))
            {
                return Ok(0);
            }
            match self.inner.read(buf) {
                Err(err)
                    if matches!(
                        err.kind(),
                        std::io::ErrorKind::WouldBlock
                            | std::io::ErrorKind::TimedOut
                            | std::io::ErrorKind::Interrupted
                    ) =>
                {
                    continue
                }
                other => return other,
            }
        }
    }
}

/// Open an SSE stream and return a reader positioned at the event-stream
/// body (chunked transfer coding is decoded transparently).
pub fn open_sse(
    path_and_query: &str,
    cancelled: Option<Arc<AtomicBool>>,
) -> Result<Box<dyn Read + Send>, String> {
    let upstream = resolve_upstream()?;
    validate_path(path_and_query)?;
    let host = host_header(&upstream);
    let auth = auth_header(&upstream)?;
    let mut stream = connect_upstream(&upstream)?;
    let req = format!(
        "GET {path_and_query} HTTP/1.1\r\nHost: {host}\r\n{auth}Accept: text/event-stream\r\nConnection: keep-alive\r\n\r\n"
    );
    stream
        .write_all(req.as_bytes())
        .map_err(|e| format!("sse write: {e}"))?;
    let _ = stream.flush();
    stream.set_read_timeout(Some(SSE_POLL_INTERVAL));

    let mut reader = BufReader::new(PollingReader {
        inner: stream,
        cancelled,
    });
    let mut header_bytes = 0usize;
    let mut status_line = String::new();
    let n = reader
        .read_line(&mut status_line)
        .map_err(|e| format!("sse header read: {e}"))?;
    if n == 0 {
        return Err("sse closed during headers".into());
    }
    header_bytes += n;
    let status = parse_status_line(status_line.trim_end())?;
    let mut chunked = false;
    loop {
        let mut line = String::new();
        let n = reader
            .read_line(&mut line)
            .map_err(|e| format!("sse header read: {e}"))?;
        if n == 0 {
            return Err("sse closed during headers".into());
        }
        header_bytes += n;
        if header_bytes > MAX_RESPONSE_HEADER_BYTES {
            return Err("sse headers too large".into());
        }
        let line = line.trim_end_matches(['\r', '\n']);
        if line.is_empty() {
            break;
        }
        if let Some((name, value)) = line.split_once(':') {
            if name.trim().eq_ignore_ascii_case("transfer-encoding")
                && value.to_ascii_lowercase().contains("chunked")
            {
                chunked = true;
            }
        }
    }
    if status != 200 {
        return Err(format!("sse request failed with HTTP {status}"));
    }
    if chunked {
        Ok(Box::new(ChunkedReader::new(reader)))
    } else {
        Ok(Box::new(reader))
    }
}

fn resolve_upstream() -> Result<Upstream, String> {
    if let Ok(raw) = std::env::var("VZCTL_API_LISTEN") {
        return parse_listen(&raw);
    }
    let state = crate::terminal::vzctl_state_dir_path();
    Ok(Upstream::Unix(state.join("api.sock")))
}

fn parse_listen(raw: &str) -> Result<Upstream, String> {
    let trimmed = raw.trim();
    if let Some(path) = trimmed.strip_prefix("unix:") {
        if path.is_empty() {
            return Err("VZCTL_API_LISTEN unix path empty".into());
        }
        return Ok(Upstream::Unix(PathBuf::from(path)));
    }
    if let Some(rest) = trimmed.strip_prefix("tcp:") {
        let (host, port) = rest
            .rsplit_once(':')
            .ok_or_else(|| "VZCTL_API_LISTEN tcp needs host:port".to_string())?;
        let host = if host == "localhost" {
            "127.0.0.1"
        } else {
            host
        };
        return Ok(Upstream::Tcp(format!("{host}:{port}")));
    }
    Err(format!(
        "VZCTL_API_LISTEN must be unix:<path> or tcp:host:port, got {trimmed}"
    ))
}

fn connect_upstream(upstream: &Upstream) -> Result<UpstreamStream, String> {
    match upstream {
        Upstream::Unix(path) => {
            let mut last = None;
            for _ in 0..20 {
                match UnixStream::connect(path) {
                    Ok(stream) => {
                        let _ = stream.set_write_timeout(Some(WRITE_TIMEOUT));
                        return Ok(UpstreamStream::Unix(stream));
                    }
                    Err(err) => {
                        last = Some(err.to_string());
                        thread::sleep(Duration::from_millis(50));
                    }
                }
            }
            Err(format!(
                "Supervisor REST nicht erreichbar ({}): {}. Ist `vz-supervisor serve` aktiv?",
                path.display(),
                last.unwrap_or_else(|| "failed".into())
            ))
        }
        Upstream::Tcp(addr) => {
            let stream = TcpStream::connect(addr).map_err(|e| {
                format!(
                    "Supervisor REST nicht erreichbar ({addr}): {e}. Ist `vz-supervisor serve` aktiv?"
                )
            })?;
            let _ = stream.set_write_timeout(Some(WRITE_TIMEOUT));
            Ok(UpstreamStream::Tcp(stream))
        }
    }
}

fn parse_status_line(status_line: &str) -> Result<u16, String> {
    status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .ok_or_else(|| format!("api bad status line: {status_line}"))
}

fn parse_http_response(raw: &[u8], head_only: bool) -> Result<ApiResponse, String> {
    let sep = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| "api response missing header terminator".to_string())?;
    let header_bytes = &raw[..sep];
    let body_bytes = &raw[sep + 4..];
    let header_text = String::from_utf8_lossy(header_bytes);
    let mut lines = header_text.split("\r\n");
    let status_line = lines
        .next()
        .ok_or_else(|| "api response missing status line".to_string())?;
    let status = parse_status_line(status_line)?;

    let mut etag = None;
    let mut content_type = None;
    let mut content_length: Option<usize> = None;
    let mut chunked = false;
    for line in lines {
        let Some((name, value)) = line.split_once(':') else {
            continue;
        };
        let name = name.trim().to_ascii_lowercase();
        let value = value.trim();
        match name.as_str() {
            "etag" => etag = Some(value.to_string()),
            "content-type" => content_type = Some(value.to_string()),
            "content-length" => content_length = value.parse().ok(),
            "transfer-encoding" => chunked = value.to_ascii_lowercase().contains("chunked"),
            _ => {}
        }
    }

    let body = if head_only || matches!(status, 204 | 304) {
        String::new()
    } else if chunked {
        let mut decoded = Vec::new();
        ChunkedReader::new(BufReader::new(body_bytes))
            .read_to_end(&mut decoded)
            .map_err(|e| format!("api chunked body: {e}"))?;
        String::from_utf8_lossy(&decoded).into_owned()
    } else if let Some(len) = content_length {
        let bytes = body_bytes
            .get(..len)
            .ok_or_else(|| "api response body interrupted".to_string())?;
        String::from_utf8_lossy(bytes).into_owned()
    } else {
        String::from_utf8_lossy(body_bytes).into_owned()
    };

    Ok(ApiResponse {
        status,
        body,
        content_type,
        etag,
    })
}

/// Streaming decoder for HTTP/1.1 `Transfer-Encoding: chunked`.
struct ChunkedReader<R: BufRead> {
    inner: R,
    remaining: usize,
    done: bool,
}

impl<R: BufRead> ChunkedReader<R> {
    fn new(inner: R) -> Self {
        Self {
            inner,
            remaining: 0,
            done: false,
        }
    }

    fn invalid(message: &str) -> std::io::Error {
        std::io::Error::new(std::io::ErrorKind::InvalidData, message.to_string())
    }

    fn read_size_line(&mut self) -> std::io::Result<usize> {
        let mut line = String::new();
        if self.inner.read_line(&mut line)? == 0 {
            return Err(Self::invalid("unexpected eof in chunk size"));
        }
        let size = line
            .trim_end_matches(['\r', '\n'])
            .split(';')
            .next()
            .unwrap_or("")
            .trim();
        usize::from_str_radix(size, 16).map_err(|_| Self::invalid("invalid chunk size"))
    }

    fn consume_crlf(&mut self) -> std::io::Result<()> {
        let mut line = String::new();
        self.inner.read_line(&mut line)?;
        if line.trim_end_matches(['\r', '\n']).is_empty() {
            Ok(())
        } else {
            Err(Self::invalid("missing chunk terminator"))
        }
    }
}

impl<R: BufRead> Read for ChunkedReader<R> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if self.done || buf.is_empty() {
            return Ok(0);
        }
        if self.remaining == 0 {
            let size = self.read_size_line()?;
            if size == 0 {
                // Skip optional trailers up to the terminating empty line.
                loop {
                    let mut line = String::new();
                    if self.inner.read_line(&mut line)? == 0
                        || line.trim_end_matches(['\r', '\n']).is_empty()
                    {
                        break;
                    }
                }
                self.done = true;
                return Ok(0);
            }
            self.remaining = size;
        }
        let want = buf.len().min(self.remaining);
        let n = self.inner.read(&mut buf[..want])?;
        if n == 0 {
            return Err(Self::invalid("unexpected eof in chunk data"));
        }
        self.remaining -= n;
        if self.remaining == 0 {
            self.consume_crlf()?;
        }
        Ok(n)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_crlf_injection_and_foreign_paths() {
        let ok = build_request("get", "/v1/vms?x=1", "localhost", "", &[], b"").unwrap();
        assert!(ok.starts_with("GET /v1/vms?x=1 HTTP/1.1\r\n"));
        for bad in [
            "/v1/vms\r\nX-Evil: 1",
            "/v1/vms HTTP/1.1",
            "/v2/vms",
            "/healthz",
            "http://evil/v1/vms",
            "/v1/../admin",
            "/v1/vms#frag",
        ] {
            assert!(
                build_request("GET", bad, "localhost", "", &[], b"").is_err(),
                "{bad}"
            );
        }
        assert!(build_request("GET\r\n", "/v1/vms", "localhost", "", &[], b"").is_err());
        assert!(build_request("CONNECT", "/v1/vms", "localhost", "", &[], b"").is_err());
        let evil_value = vec![("X-A".to_string(), "1\r\nX-B: 2".to_string())];
        assert!(build_request("GET", "/v1/vms", "localhost", "", &evil_value, b"").is_err());
        let evil_name = vec![("X A".to_string(), "1".to_string())];
        assert!(build_request("GET", "/v1/vms", "localhost", "", &evil_name, b"").is_err());
    }

    #[test]
    fn drops_caller_framing_headers() {
        let headers = vec![
            ("Content-Length".to_string(), "999".to_string()),
            ("Transfer-Encoding".to_string(), "chunked".to_string()),
            ("Content-Type".to_string(), "text/yaml".to_string()),
        ];
        let req =
            build_request("PUT", "/v1/oidc/uplink", "localhost", "", &headers, b"abc").unwrap();
        assert!(req.contains("Content-Length: 3\r\n"));
        assert!(!req.contains("999"));
        assert!(!req.to_ascii_lowercase().contains("transfer-encoding"));
        assert!(req.contains("Content-Type: text/yaml\r\n"));
        assert!(!req.contains("application/json"));
    }

    #[test]
    fn decodes_chunked_responses() {
        let raw = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: application/json\r\n\r\n4\r\n{\"a\"\r\n5;ext=1\r\n:true\r\n1\r\n}\r\n0\r\nX-Trailer: y\r\n\r\n";
        let response = parse_http_response(raw, false).unwrap();
        assert_eq!(response.status, 200);
        assert_eq!(response.body, "{\"a\":true}");
        assert!(parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n",
            false
        )
        .is_err());
    }

    #[test]
    fn only_complete_document_bodies_carry_their_revision_to_the_editor() {
        let reply = b"HTTP/1.1 200 OK\r\nETag: \"abc\"\r\nContent-Length: 4\r\n\r\nbody";
        let document = parse_http_response(reply, false).unwrap();
        assert_eq!(document.etag.as_deref(), Some("\"abc\""));
        assert_eq!(document.body, "body");
        let truncated = &reply[..reply.len() - 3];
        assert!(parse_http_response(truncated, false).is_err());
        assert!(parse_http_response(truncated, true)
            .unwrap()
            .body
            .is_empty());
    }

    #[test]
    fn honours_content_length() {
        let raw = b"HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\n\r\n{}garbage";
        let response = parse_http_response(raw, false).unwrap();
        assert_eq!(response.status, 404);
        assert_eq!(response.body, "{}");
    }
}
