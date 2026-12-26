//! Shared JSON-RPC-over-UDS client for the supervisor (`vz.sock`) and other
//! line-framed JSON-RPC daemons.
//!
//! Wire format (unchanged): one request object per line
//! `{"jsonrpc":"2.0","method":…,"params":…,"id":1}`, one response line back.
//!
//! Every call states its timeouts explicitly ([`Timeouts`]). Failures are
//! typed ([`RpcError`]) so callers classify them by kind — exit-code mapping
//! goes through one function ([`RpcError::exit_code`]) driven by a per
//! command-family [`ExitPolicy`], and retry decisions use
//! [`RpcError::is_transient`] instead of matching error strings.

use crate::exit::{EXIT_INCOMPLETE_JOURNAL, EXIT_INVALID_INPUT, EXIT_LEASE_HELD};
use crate::failure::Failure;
use serde_json::{json, Value};
use std::fmt;
use std::io::{self, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// JSON-RPC 2.0 "Invalid params".
pub(crate) const RPC_INVALID_PARAMS: i64 = -32602;

/// Socket timeouts for one call. `read` bounds each blocking read (and the
/// whole response when [`CallOptions::deadline`] is set); `write` bounds the
/// request write.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct Timeouts {
    pub(crate) read: Duration,
    pub(crate) write: Duration,
}

impl Timeouts {
    /// Same timeout for read and write.
    pub(crate) const fn secs(secs: u64) -> Self {
        Self::new(secs, secs)
    }

    pub(crate) const fn new(read_secs: u64, write_secs: u64) -> Self {
        Self {
            read: Duration::from_secs(read_secs),
            write: Duration::from_secs(write_secs),
        }
    }

    /// Long-running calls: `read_secs` for the response, write capped at 10s.
    pub(crate) fn long_read(read_secs: u64) -> Self {
        Self::new(read_secs, read_secs.min(10))
    }
}

/// What a response without a `result` member means.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum MissingResult {
    /// [`RpcError::MissingResult`].
    Error,
    /// `Value::Null` (methods whose Swift handler returns `nil`).
    Null,
}

#[derive(Clone, Copy, Debug)]
pub(crate) struct CallOptions {
    pub(crate) timeouts: Timeouts,
    pub(crate) missing_result: MissingResult,
    /// Upper bound for the response line; `None` = unbounded.
    pub(crate) max_response_bytes: Option<usize>,
    /// Bound the whole response by `timeouts.read` instead of each read.
    pub(crate) deadline: bool,
}

impl CallOptions {
    pub(crate) const fn new(timeouts: Timeouts) -> Self {
        Self {
            timeouts,
            missing_result: MissingResult::Error,
            max_response_bytes: None,
            deadline: false,
        }
    }

    pub(crate) const fn nullable(mut self) -> Self {
        self.missing_result = MissingResult::Null;
        self
    }

    /// Hard total deadline and response-size cap (diagnose bundles).
    pub(crate) const fn bounded(mut self, max_response_bytes: usize) -> Self {
        self.max_response_bytes = Some(max_response_bytes);
        self.deadline = true;
        self
    }
}

/// The `error` member of a JSON-RPC response.
#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct RemoteError {
    pub(crate) code: Option<i64>,
    pub(crate) message: Option<String>,
    pub(crate) data: Option<Value>,
}

impl RemoteError {
    fn from_value(error: &Value) -> Self {
        Self {
            code: error.get("code").and_then(Value::as_i64),
            message: error
                .get("message")
                .and_then(Value::as_str)
                .map(str::to_string),
            data: error.get("data").filter(|data| !data.is_null()).cloned(),
        }
    }

    pub(crate) fn message_or(&self, default: &str) -> String {
        self.message.clone().unwrap_or_else(|| default.to_string())
    }

    fn data_exit_code(&self) -> Option<u8> {
        self.data
            .as_ref()
            .and_then(|data| data.get("exit_code"))
            .and_then(Value::as_u64)
            .and_then(|code| u8::try_from(code).ok())
    }
}

/// A failed supervisor call, by kind.
#[derive(Debug)]
pub(crate) enum RpcError {
    Connect { socket: PathBuf, source: io::Error },
    Setup(io::Error),
    Write(io::Error),
    Read(io::Error),
    ResponseTooLarge(usize),
    Decode(serde_json::Error),
    Remote(RemoteError),
    MissingResult,
}

/// Remote errors carry no structured "retryable" code (the daemons answer
/// with generic JSON-RPC codes), so the only signal is which upstream the
/// supervisor reports as unavailable. Matched against remote messages only —
/// never against local transport errors, which are classified by
/// `io::ErrorKind`.
const TRANSIENT_REMOTE_MARKERS: &[&str] = &[
    "vz-edge",
    "dns-bind",
    "did not respond",
    "timeout",
    "Timed out",
    "Connection reset",
    "Connection refused",
    "Resource temporarily unavailable",
    "WouldBlock",
    "os error 35",
];

fn transient_io(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::WouldBlock
            | io::ErrorKind::TimedOut
            | io::ErrorKind::ConnectionReset
            | io::ErrorKind::ConnectionRefused
    )
}

impl RpcError {
    pub(crate) fn remote(&self) -> Option<&RemoteError> {
        match self {
            Self::Remote(remote) => Some(remote),
            _ => None,
        }
    }

    /// Local I/O failure underlying this error, if any.
    pub(crate) fn io_kind(&self) -> Option<io::ErrorKind> {
        match self {
            Self::Connect { source, .. } => Some(source.kind()),
            Self::Setup(error) | Self::Write(error) | Self::Read(error) => Some(error.kind()),
            _ => None,
        }
    }

    /// Worth retrying: socket busy/refused/reset/timed out, or the
    /// supervisor reports an upstream daemon as temporarily unavailable.
    pub(crate) fn is_transient(&self) -> bool {
        match self {
            Self::Connect { source, .. } => transient_io(source),
            Self::Setup(error) | Self::Write(error) | Self::Read(error) => transient_io(error),
            Self::Remote(remote) => remote.message.as_deref().is_some_and(|message| {
                TRANSIENT_REMOTE_MARKERS
                    .iter()
                    .any(|marker| message.contains(marker))
            }),
            Self::ResponseTooLarge(_) | Self::Decode(_) | Self::MissingResult => false,
        }
    }

    /// The one error → exit-code mapping.
    pub(crate) fn exit_code(&self, policy: &ExitPolicy) -> u8 {
        let Self::Remote(remote) = self else {
            return policy.transport;
        };
        if policy.pass_through_data_exit_code {
            if let Some(code) = remote.data_exit_code() {
                return code;
            }
        }
        if policy.pass_through_journal_codes {
            match remote.code {
                Some(5) => return EXIT_INCOMPLETE_JOURNAL,
                Some(6) => return EXIT_LEASE_HELD,
                _ => {}
            }
        }
        if policy.invalid_params_as_input && remote.code == Some(RPC_INVALID_PARAMS) {
            return EXIT_INVALID_INPUT;
        }
        policy.remote
    }

    /// Transport errors use the shared wording; remote errors the
    /// supervisor's message (or `remote_default`).
    pub(crate) fn message(&self, remote_default: &str) -> String {
        match self {
            Self::Remote(remote) => remote.message_or(remote_default),
            other => other.to_string(),
        }
    }

    pub(crate) fn into_failure(self, policy: &ExitPolicy) -> Failure {
        Failure::new(self.exit_code(policy), self.message(policy.remote_message))
    }
}

impl fmt::Display for RpcError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Connect { socket, source } => {
                write!(f, "supervisor socket {}: {source}", socket.display())
            }
            Self::Setup(error) => write!(f, "supervisor timeout setup: {error}"),
            Self::Write(error) => write!(f, "supervisor request: {error}"),
            Self::Read(error) => write!(f, "supervisor response: {error}"),
            Self::ResponseTooLarge(limit) => {
                write!(f, "supervisor response exceeds {limit} bytes")
            }
            Self::Decode(error) => write!(f, "invalid supervisor response: {error}"),
            Self::Remote(remote) => {
                f.write_str(remote.message.as_deref().unwrap_or("supervisor rpc error"))
            }
            Self::MissingResult => f.write_str("supervisor response has no result"),
        }
    }
}

/// How one command family maps [`RpcError`]s to stable exit codes.
#[derive(Clone, Copy, Debug)]
pub(crate) struct ExitPolicy {
    /// Connect/I/O/decode/missing-result failures.
    pub(crate) transport: u8,
    /// Remote errors not matched by the rules below.
    pub(crate) remote: u8,
    /// JSON-RPC `-32602` → `EXIT_INVALID_INPUT`.
    pub(crate) invalid_params_as_input: bool,
    /// Honor `error.data.exit_code` from the supervisor.
    pub(crate) pass_through_data_exit_code: bool,
    /// Remote `error.code` 5/6 → journal/lease exit codes (ADR 0003).
    pub(crate) pass_through_journal_codes: bool,
    /// Message when a remote error has none.
    pub(crate) remote_message: &'static str,
}

impl ExitPolicy {
    /// Transport and remote failures share `code`.
    pub(crate) const fn uniform(code: u8, remote_message: &'static str) -> Self {
        Self {
            transport: code,
            remote: code,
            invalid_params_as_input: false,
            pass_through_data_exit_code: false,
            pass_through_journal_codes: false,
            remote_message,
        }
    }

    /// Transport → `transport`; invalid params → input error; else `remote`.
    pub(crate) const fn domain(transport: u8, remote: u8, remote_message: &'static str) -> Self {
        Self {
            transport,
            remote,
            invalid_params_as_input: true,
            pass_through_data_exit_code: false,
            pass_through_journal_codes: false,
            remote_message,
        }
    }
}

/// Call `method`; a response without `result` is an error.
pub(crate) fn call(
    socket: &Path,
    method: &str,
    params: Value,
    timeouts: Timeouts,
) -> Result<Value, RpcError> {
    call_with(socket, method, params, CallOptions::new(timeouts))
}

pub(crate) fn call_with(
    socket: &Path,
    method: &str,
    params: Value,
    options: CallOptions,
) -> Result<Value, RpcError> {
    let started = Instant::now();
    let mut stream = UnixStream::connect(socket).map_err(|source| RpcError::Connect {
        socket: socket.to_path_buf(),
        source,
    })?;
    stream
        .set_read_timeout(Some(options.timeouts.read))
        .and_then(|_| stream.set_write_timeout(Some(options.timeouts.write)))
        .map_err(RpcError::Setup)?;
    let request = json!({
        "jsonrpc": "2.0",
        "method": method,
        "params": params,
        "id": 1,
    });
    writeln!(stream, "{request}").map_err(RpcError::Write)?;
    let deadline = options.deadline.then(|| started + options.timeouts.read);
    let line = read_line(&mut stream, deadline, options.max_response_bytes)?;
    let response: Value = serde_json::from_slice(&line).map_err(RpcError::Decode)?;
    if let Some(error) = response.get("error").filter(|error| !error.is_null()) {
        return Err(RpcError::Remote(RemoteError::from_value(error)));
    }
    match (response.get("result"), options.missing_result) {
        (Some(result), _) => Ok(result.clone()),
        (None, MissingResult::Null) => Ok(Value::Null),
        (None, MissingResult::Error) => Err(RpcError::MissingResult),
    }
}

/// Read up to and including the first `\n` (or EOF).
fn read_line(
    stream: &mut UnixStream,
    deadline: Option<Instant>,
    limit: Option<usize>,
) -> Result<Vec<u8>, RpcError> {
    let mut line = Vec::new();
    let mut chunk = [0u8; 8192];
    loop {
        if let Some(deadline) = deadline {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(RpcError::Read(io::ErrorKind::TimedOut.into()));
            }
            if let Err(error) = stream.set_read_timeout(Some(remaining)) {
                // macOS returns EINVAL once the peer has closed, even if a
                // complete reply is buffered. call_with already installed a
                // finite timeout before writing. Drain the reply or EOF.
                if !cfg!(target_os = "macos") || error.raw_os_error() != Some(libc::EINVAL) {
                    return Err(RpcError::Setup(error));
                }
            }
        }
        let count = match stream.read(&mut chunk) {
            Ok(count) => count,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(RpcError::Read(error)),
        };
        if count == 0 {
            return Ok(line);
        }
        let newline = chunk[..count].iter().position(|byte| *byte == b'\n');
        line.extend_from_slice(&chunk[..newline.map_or(count, |index| index + 1)]);
        if let Some(limit) = limit.filter(|limit| line.len() > *limit) {
            return Err(RpcError::ResponseTooLarge(limit));
        }
        if newline.is_some() {
            return Ok(line);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::exit::{EXIT_NETWORK, EXIT_OPERATION, EXIT_SUPERVISOR};
    use std::io::{BufRead, BufReader};
    use std::os::unix::net::UnixListener;

    /// Serve one connection: reply with `response(request)` (raw line).
    fn serve_once(
        name: &str,
        response: impl FnOnce(Value) -> String + Send + 'static,
    ) -> (PathBuf, std::thread::JoinHandle<()>) {
        let path = PathBuf::from(format!("/tmp/vzrpc-{name}-{}.sock", std::process::id()));
        let _ = std::fs::remove_file(&path);
        let listener = UnixListener::bind(&path).unwrap();
        let handle = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut line = String::new();
            BufReader::new(&stream).read_line(&mut line).unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            let reply = response(request);
            stream.write_all(reply.as_bytes()).unwrap();
        });
        (path, handle)
    }

    #[test]
    fn call_sends_one_request_line_and_returns_result() {
        let (path, server) = serve_once("ok", |request| {
            assert_eq!(request["jsonrpc"], "2.0");
            assert_eq!(request["method"], "net.list");
            assert_eq!(request["params"], json!({"a": 1}));
            format!(
                "{}\n",
                json!({"jsonrpc":"2.0","id":request["id"],"result":{"ok":true}})
            )
        });
        let result = call(&path, "net.list", json!({"a": 1}), Timeouts::secs(5)).unwrap();
        assert_eq!(result, json!({"ok": true}));
        server.join().unwrap();
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn missing_result_is_error_unless_nullable() {
        let reply = |request: Value| format!("{}\n", json!({"jsonrpc":"2.0","id":request["id"]}));
        let (path, server) = serve_once("missing", reply);
        let error = call(&path, "x", json!({}), Timeouts::secs(5)).unwrap_err();
        assert!(matches!(error, RpcError::MissingResult));
        assert_eq!(error.to_string(), "supervisor response has no result");
        server.join().unwrap();
        let (path, server) = serve_once("nullable", reply);
        let options = CallOptions::new(Timeouts::secs(5)).nullable();
        assert_eq!(
            call_with(&path, "x", json!({}), options).unwrap(),
            Value::Null
        );
        server.join().unwrap();
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn remote_errors_map_through_exit_policy() {
        let (path, server) = serve_once("remote", |request| {
            format!(
                "{}\n",
                json!({"jsonrpc":"2.0","id":request["id"],"error":{"code":-32602,"message":"bad cidr"}})
            )
        });
        let error = call(&path, "net.create", json!({}), Timeouts::secs(5)).unwrap_err();
        server.join().unwrap();
        std::fs::remove_file(path).unwrap();
        let network = ExitPolicy::domain(EXIT_SUPERVISOR, EXIT_NETWORK, "network operation failed");
        assert_eq!(error.exit_code(&network), EXIT_INVALID_INPUT);
        assert_eq!(
            error.exit_code(&ExitPolicy::uniform(EXIT_SUPERVISOR, "x")),
            EXIT_SUPERVISOR
        );
        let failure = error.into_failure(&network);
        assert_eq!(failure.message, "bad cidr");
    }

    #[test]
    fn exit_policy_pass_throughs() {
        let remote = |code: i64, data: Option<Value>| {
            RpcError::Remote(RemoteError {
                code: Some(code),
                message: None,
                data,
            })
        };
        let mut policy = ExitPolicy::uniform(EXIT_OPERATION, "supervisor error");
        assert_eq!(remote(6, None).exit_code(&policy), EXIT_OPERATION);
        policy.pass_through_journal_codes = true;
        assert_eq!(remote(5, None).exit_code(&policy), EXIT_INCOMPLETE_JOURNAL);
        assert_eq!(remote(6, None).exit_code(&policy), EXIT_LEASE_HELD);
        policy.pass_through_data_exit_code = true;
        assert_eq!(
            remote(-1, Some(json!({"exit_code": 17}))).exit_code(&policy),
            17
        );
        assert_eq!(
            remote(-1, None).message("supervisor error"),
            "supervisor error"
        );
        let missing = RpcError::MissingResult;
        assert_eq!(missing.exit_code(&policy), EXIT_OPERATION);
    }

    #[test]
    fn connect_errors_are_typed_and_classified_by_io_kind() {
        let path = PathBuf::from(format!("/tmp/vzrpc-absent-{}.sock", std::process::id()));
        let error = call(&path, "x", json!({}), Timeouts::secs(1)).unwrap_err();
        assert_eq!(error.io_kind(), Some(io::ErrorKind::NotFound));
        assert!(!error.is_transient(), "missing socket is not transient");
        assert!(error
            .to_string()
            .starts_with(&format!("supervisor socket {}: ", path.display())));
        let refused = RpcError::Connect {
            socket: path,
            source: io::ErrorKind::ConnectionRefused.into(),
        };
        assert!(refused.is_transient());
    }

    #[test]
    fn bounded_read_drains_a_reply_after_the_peer_has_closed() {
        let (mut client, mut peer) = UnixStream::pair().unwrap();
        let timeout = Duration::from_secs(2);
        client.set_read_timeout(Some(timeout)).unwrap();
        peer.write_all(b"reply\n").unwrap();
        drop(peer);
        let line = read_line(&mut client, Some(Instant::now() + timeout), Some(16)).unwrap();
        assert_eq!(line, b"reply\n");
    }

    #[test]
    fn bounded_calls_cap_response_size() {
        let (path, server) = serve_once("big", |_| format!("{}\n", "x".repeat(2048)));
        let options = CallOptions::new(Timeouts::secs(2)).bounded(1024);
        let error = call_with(&path, "x", json!({}), options).unwrap_err();
        assert!(matches!(error, RpcError::ResponseTooLarge(1024)));
        server.join().unwrap();
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn transient_classification_uses_kind_for_transport_errors() {
        // EAGAIN from SO_RCVTIMEO on macOS.
        assert!(RpcError::Read(io::Error::from_raw_os_error(libc::EAGAIN)).is_transient());
        assert!(RpcError::Write(io::ErrorKind::ConnectionReset.into()).is_transient());
        assert!(!RpcError::Write(io::ErrorKind::BrokenPipe.into()).is_transient());
        let decode = serde_json::from_str::<Value>("").unwrap_err();
        assert!(!RpcError::Decode(decode).is_transient());
        assert!(!RpcError::MissingResult.is_transient());
    }
}
