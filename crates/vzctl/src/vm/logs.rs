use super::*;
use std::io::{self, Read};
use std::os::unix::fs::OpenOptionsExt;

/// Guest log filters, mapped onto iwatch `/api/logs` query parameters.
#[derive(Clone, Copy, Debug, Default)]
pub(super) struct LogQuery<'a> {
    pub(super) tail: usize,
    pub(super) q: Option<&'a str>,
    pub(super) min_level: Option<&'a str>,
    pub(super) group_field: Option<&'a str>,
    pub(super) group_value: Option<&'a str>,
    pub(super) filters: &'a [(String, String)],
}

/// One `vzctl vm logs` invocation.
#[derive(Clone, Copy, Debug)]
pub(super) struct LogsRequest<'a> {
    pub(super) id: &'a str,
    pub(super) source: &'a str,
    pub(super) follow: bool,
    pub(super) list_sources: bool,
    pub(super) restart: bool,
    pub(super) wait_service: Duration,
    pub(super) query: LogQuery<'a>,
}

pub(super) fn logs_vm(request: &LogsRequest<'_>, socket_path: &Path) -> Result<Value, Failure> {
    if request.list_sources {
        return list_log_sources(request.id, socket_path);
    }
    if request.source != "serial" {
        return guest_logs_vm(request, socket_path);
    }
    logs_serial_vm(request.id, request.follow, request.query.tail)
}

pub(super) fn logs_serial_vm(id: &str, follow: bool, tail: usize) -> Result<Value, Failure> {
    validate_vm_id(id)?;
    let bundle = bundle_path(id);
    if !bundle.join("vm.json").is_file() {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!("VM bundle not found: {}", bundle.display()),
        ));
    }
    let path = serial_log_path(id);
    if !path.is_file() {
        return Err(Failure::new(
            EXIT_SUPERVISOR,
            format!(
                "serial log missing: {} (is the VM started?)",
                path.display()
            ),
        ));
    }

    let (lines, redacted) = read_serial_tail(&path, tail)?;
    if follow {
        for line in &lines {
            println!("{line}");
        }
        follow_serial_log(&path)?;
        return Ok(json!({
            "apiVersion": API_VERSION,
            "command": "vm.logs",
            "status": "ok",
            "exit_code": 0,
            "summary": {
                "message": format!("followed serial log for {id}"),
                "vm_id": id,
                "source": "serial",
                "lines": lines.len(),
                "redacted": redacted,
            },
            "log": {
                "path": path.display().to_string(),
                "source": "serial",
            },
        }));
    }

    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.logs",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": format!("serial log for {id}"),
            "vm_id": id,
            "source": "serial",
            "lines": lines.len(),
            "redacted": redacted,
        },
        "log": {
            "path": path.display().to_string(),
            "source": "serial",
        },
        "lines": lines,
    }))
}

/// Returns the last `tail` lines with secrets redacted, and how many were.
/// Serial output is raw bytes, so invalid UTF-8 is replaced instead of rejected.
pub(super) fn read_serial_tail(path: &Path, tail: usize) -> Result<(Vec<String>, usize), Failure> {
    let bytes = fs::read(path).map_err(|error| {
        Failure::new(
            EXIT_SUPERVISOR,
            format!("cannot read serial log {}: {error}", path.display()),
        )
    })?;
    let shown: Vec<(String, bool)> = tail_lines(&String::from_utf8_lossy(&bytes), tail)
        .into_iter()
        .map(redact_log_line)
        .collect();
    let redacted = shown.iter().filter(|(_, hit)| *hit).count();
    Ok((shown.into_iter().map(|(line, _)| line).collect(), redacted))
}

fn tail_lines(content: &str, tail: usize) -> Vec<&str> {
    let mut lines: Vec<_> = content.lines().rev().take(tail).collect();
    lines.reverse();
    lines
}

/// Read only the end of a regular serial file. The stack reader extracts the
/// timestamp before redacting the message, just as for guest and Docker logs.
pub(crate) fn serial_snapshot(
    id: &str,
    tail: usize,
    limit: u64,
) -> io::Result<(Vec<String>, bool)> {
    if !bundle_path(id).join("vm.json").metadata()?.is_file() {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut file = File::options()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW)
        .open(serial_log_path(id))?;
    let metadata = file.metadata()?;
    if !metadata.is_file() {
        return Err(io::ErrorKind::InvalidData.into());
    }
    // Include one byte before the window to distinguish a complete first
    // line from a fragment that may be missing its sensitive field name.
    let start = metadata.len().saturating_sub(limit + 1);
    file.seek(SeekFrom::Start(start))?;
    let mut bytes = Vec::new();
    file.take(limit + 1).read_to_end(&mut bytes)?;
    let truncated = bytes.len() as u64 > limit;
    let bytes = if truncated {
        bytes
            .splitn(2, |&byte| byte == b'\n')
            .nth(1)
            .unwrap_or_default()
    } else {
        &bytes
    };
    let content = String::from_utf8_lossy(bytes);
    let lines = tail_lines(&content, tail)
        .into_iter()
        .map(str::to_owned)
        .collect();
    Ok((lines, truncated))
}

pub(super) fn follow_serial_log(path: &Path) -> Result<(), Failure> {
    let mut file = File::open(path).map_err(|error| {
        Failure::new(
            EXIT_SUPERVISOR,
            format!("cannot open serial log {}: {error}", path.display()),
        )
    })?;
    file.seek(SeekFrom::End(0)).map_err(|error| {
        Failure::new(
            EXIT_SUPERVISOR,
            format!("cannot seek serial log {}: {error}", path.display()),
        )
    })?;
    let mut reader = BufReader::new(file);
    let mut buffer = Vec::new();
    loop {
        buffer.clear();
        match reader.read_until(b'\n', &mut buffer) {
            Ok(0) => {
                thread::sleep(Duration::from_millis(200));
                // Re-open if truncated (VM restart).
                let metadata = fs::metadata(path).ok();
                let pos = reader.stream_position().unwrap_or(0);
                if let Some(meta) = metadata {
                    if pos > meta.len() {
                        let mut file = File::open(path).map_err(|error| {
                            Failure::new(
                                EXIT_SUPERVISOR,
                                format!("cannot reopen serial log {}: {error}", path.display()),
                            )
                        })?;
                        file.seek(SeekFrom::Start(0)).ok();
                        reader = BufReader::new(file);
                    }
                }
            }
            Ok(_) => {
                let line = String::from_utf8_lossy(&buffer);
                let (value, _) = redact_log_line(line.trim_end_matches(['\r', '\n']));
                println!("{value}");
            }
            Err(error) => {
                return Err(Failure::new(
                    EXIT_SUPERVISOR,
                    format!("serial log follow read: {error}"),
                ));
            }
        }
    }
}

pub(super) fn journald_units_for_vm(id: &str, socket_path: &Path) -> Vec<String> {
    let (project, _) = match crate::config::split_runtime_vm_id(id) {
        Some(parts) => parts,
        None => return Vec::new(),
    };
    let stacks = match rpc(socket_path, "stacks.list", json!({})) {
        Ok(value) => value,
        Err(_) => return Vec::new(),
    };
    for stack in stacks["stacks"].as_array().into_iter().flatten() {
        let path = stack["path"].as_str().unwrap_or_default();
        if path.is_empty() {
            continue;
        }
        if let Ok(environment) =
            crate::config::validate_path(&crate::config::config_path(Path::new(path)))
        {
            if environment.spec.project == project {
                return crate::config::journald_units_for_runtime_vm(&environment, id);
            }
        }
    }
    Vec::new()
}

pub(super) fn merge_log_sources(id: &str, socket_path: &Path) -> Result<Vec<Value>, Failure> {
    validate_vm_id(id)?;
    let mut sources = Vec::new();
    for unit in journald_units_for_vm(id, socket_path) {
        sources.push(json!({
            "name": unit,
            "kind": "journald",
        }));
    }
    let result = rpc(
        socket_path,
        "vm.agent.services.list",
        json!({ "vm_id": id }),
    )?;
    for service in result["services"].as_array().into_iter().flatten() {
        let name = service["name"].as_str().unwrap_or_default();
        if name.is_empty() {
            continue;
        }
        let kind = service["kind"].as_str().unwrap_or("iwatch");
        if kind != "iwatch" {
            continue;
        }
        if sources
            .iter()
            .any(|entry| entry["name"].as_str() == Some(name))
        {
            continue;
        }
        let mut entry = service.clone();
        if entry.get("kind").is_none() {
            entry["kind"] = json!("iwatch");
        }
        sources.push(entry);
    }
    Ok(sources)
}

pub(super) fn log_source_kind(id: &str, source: &str, socket_path: &Path) -> Option<String> {
    if journald_units_for_vm(id, socket_path)
        .iter()
        .any(|unit| unit == source)
    {
        return Some("journald".to_string());
    }
    let result = rpc(
        socket_path,
        "vm.agent.services.list",
        json!({ "vm_id": id }),
    );
    if let Ok(value) = result {
        for service in value["services"].as_array().into_iter().flatten() {
            if service["name"].as_str() == Some(source) {
                return Some(service["kind"].as_str().unwrap_or("iwatch").to_string());
            }
        }
    }
    if crate::config::is_valid_systemd_unit(source) {
        Some("journald".to_string())
    } else {
        None
    }
}

pub(super) fn list_log_sources(id: &str, socket_path: &Path) -> Result<Value, Failure> {
    let sources = merge_log_sources(id, socket_path)?;
    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.logs",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": format!("log sources for {id}"),
            "vm_id": id,
        },
        "sources": sources,
    }))
}

/// POST iwatch `/api/restart` through the published guest service.
pub(super) fn restart_guest_log_source(
    id: &str,
    source: &str,
    socket_path: &Path,
) -> Result<(), Failure> {
    let result = rpc(
        socket_path,
        "vm.agent.services.http",
        json!({
            "vm_id": id,
            "name": source,
            "method": "POST",
            "path": "/api/restart",
        }),
    )?;
    require_service_success(&result, source, "restart")
}

/// Maps a non-2xx answer of a guest log source to a guest failure.
fn require_service_success(result: &Value, source: &str, action: &str) -> Result<(), Failure> {
    let status = result["status"].as_u64().unwrap_or(0);
    let message = match status {
        200..=299 => return Ok(()),
        404 => format!("log source {source} not found"),
        _ => {
            let body = decode_services_body(result).unwrap_or_default();
            let detail = String::from_utf8_lossy(&body);
            match detail.trim() {
                "" => format!("{action} {source} failed (HTTP {status})"),
                detail => format!("{action} {source} failed (HTTP {status}): {detail}"),
            }
        }
    };
    Err(Failure::new(EXIT_GUEST, message))
}

/// Retry only a registry miss. Any upstream response means the POST reached the service.
fn restart_registered_source(
    id: &str,
    source: &str,
    socket_path: &Path,
    wait: Duration,
) -> Result<(), Failure> {
    let started = Instant::now();
    loop {
        let error = match restart_guest_log_source(id, source, socket_path) {
            Ok(()) => return Ok(()),
            Err(error) => error,
        };
        if started.elapsed() >= wait
            || error.code != EXIT_GUEST
            || error.message != "guest agent not_found: service not found"
        {
            return Err(error);
        }
        let health = rpc(socket_path, "vm.agent.health", json!({ "vm_id": id }));
        let uptime = health.ok().and_then(|health| health["uptime_ms"].as_u64());
        let delay = Duration::from_secs(5).min(wait.saturating_sub(started.elapsed()));
        if delay.is_zero()
            || !uptime.is_some_and(|ms| {
                Duration::from_millis(ms).saturating_add(delay) <= Duration::from_secs(120)
            })
        {
            return Err(error);
        }
        thread::sleep(delay);
    }
}

pub(super) fn guest_logs_vm(
    request: &LogsRequest<'_>,
    socket_path: &Path,
) -> Result<Value, Failure> {
    let LogsRequest {
        id,
        source,
        follow,
        restart,
        query,
        ..
    } = *request;
    validate_vm_id(id)?;
    if restart {
        if log_source_kind(id, source, socket_path).as_deref() == Some("journald") {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                format!("cannot restart journald source {source}"),
            ));
        }
        restart_registered_source(id, source, socket_path, request.wait_service)?;
        if !follow {
            return Ok(json!({
                "apiVersion": API_VERSION,
                "command": "vm.logs",
                "status": "ok",
                "exit_code": 0,
                "summary": {
                    "message": format!("restarted {source} on {id}"),
                    "vm_id": id,
                    "source": source,
                    "restarted": true,
                },
                "source": source,
                "restarted": true,
            }));
        }
    }
    if follow {
        follow_guest_logs(id, source, &query, socket_path)?;
        return Ok(json!({
            "apiVersion": API_VERSION,
            "command": "vm.logs",
            "status": "ok",
            "exit_code": 0,
            "summary": {
                "message": format!("followed {source} logs for {id}"),
                "vm_id": id,
                "source": source,
            },
        }));
    }

    let result = rpc(
        socket_path,
        "vm.agent.services.http",
        snapshot_params(id, source, iwatch_logs_path(false, &query)),
    )?;
    require_service_success(&result, source, "read logs of")?;
    let lines = snapshot_lines(&result, source)?;
    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.logs",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": format!("{source} logs for {id}"),
            "vm_id": id,
            "source": source,
        },
        "source": source,
        "lines": lines,
    }))
}

fn snapshot_params(id: &str, source: &str, path: String) -> Value {
    json!({
        "vm_id": id,
        "name": source,
        "method": "GET",
        "path": path,
    })
}

pub(crate) fn stack_snapshot_params(id: &str, source: &str, tail: usize) -> Value {
    // The guest's journalctl reader uses tail, iwatch uses limit.
    let path = if crate::config::is_valid_systemd_unit(source) {
        format!("/api/logs?tail={tail}")
    } else {
        iwatch_logs_path(
            false,
            &LogQuery {
                tail,
                ..LogQuery::default()
            },
        )
    };
    snapshot_params(id, source, path)
}

pub(crate) fn snapshot_lines(result: &Value, source: &str) -> Result<Value, Failure> {
    let body = decode_services_body(result)?;
    let mut parsed: Value = serde_json::from_slice(&body).map_err(|error| {
        Failure::new(
            EXIT_GUEST,
            format!("invalid log response from {source}: {error}"),
        )
    })?;
    Ok(match &mut parsed {
        Value::Object(object) => object
            .remove("lines")
            .or_else(|| object.remove("items"))
            .unwrap_or(parsed),
        _ => parsed,
    })
}

pub(super) fn follow_guest_logs(
    id: &str,
    source: &str,
    query: &LogQuery<'_>,
    socket_path: &Path,
) -> Result<(), Failure> {
    let path = iwatch_logs_path(true, query);
    let result = rpc(
        socket_path,
        "vm.agent.services.stream",
        json!({
            "vm_id": id,
            "name": source,
            "method": "GET",
            "path": path,
            "mux": true,
        }),
    )?;
    // Claim even a rejected stream so the one-shot helper can release the guest
    // immediately. Never interpret the response body of an HTTP error as SSE.
    let stream = result["socket"].as_str().map(|path| {
        UnixStream::connect(path).map_err(|error| {
            Failure::new(EXIT_SUPERVISOR, format!("guest log stream {path}: {error}"))
        })
    });
    require_service_success(&result, source, "follow logs of")?;
    let stream = stream
        .ok_or_else(|| Failure::new(EXIT_GUEST, "guest log stream did not return a socket"))??;
    if result["mux"] == true {
        read_guest_events(MuxLogReader {
            stream: Some(stream),
            frames: FrameReader::default(),
            pending: io::Cursor::default(),
        })
    } else {
        // Older helpers return the raw HTTP body and close at EOF.
        read_guest_events(stream)
    }
}

/// Expose only mux stdout to the SSE parser. A dropped connection without a
/// successful exit frame is an error, even if the last log line was complete.
struct MuxLogReader {
    stream: Option<UnixStream>,
    frames: FrameReader,
    pending: io::Cursor<Vec<u8>>,
}

impl Read for MuxLogReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        while let Some(stream) = self.stream.as_mut() {
            let count = self.pending.read(buf)?;
            if count > 0 || buf.is_empty() {
                return Ok(count);
            }
            match self
                .frames
                .next_frame()
                .map_err(|e| io::Error::other(e.message))?
            {
                None => {
                    let n = stream.read(buf)?;
                    if n == 0 {
                        return Err(io::Error::other("connection closed before log stream exit"));
                    }
                    self.frames.push(&buf[..n]);
                }
                Some((MUX_STDOUT, bytes)) => self.pending = io::Cursor::new(bytes),
                // Older agents sent the ASCII digit instead of a little-endian i32.
                Some((MUX_EXIT, bytes)) if bytes == [0; 4] || bytes == b"0" => self.stream = None,
                Some((MUX_EXIT, _)) => return Err(io::Error::other("guest log stream failed")),
                Some(_) => return Err(io::Error::other("unexpected log stream frame")),
            }
        }
        Ok(0)
    }
}

fn read_guest_events(stream: impl Read) -> Result<(), Failure> {
    let mut reader = BufReader::new(stream);
    let mut event = String::new();
    let mut data = String::new();
    loop {
        let mut line = String::new();
        let bytes = reader
            .read_line(&mut line)
            .map_err(|error| Failure::new(EXIT_GUEST, format!("log stream read: {error}")))?;
        if bytes == 0 {
            return Ok(());
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            if event == "line" || event.is_empty() {
                print_iwatch_line(&data);
            }
            event.clear();
            data.clear();
            continue;
        }
        if let Some(value) = trimmed.strip_prefix("event:") {
            event = value.trim().to_string();
        } else if let Some(value) = trimmed.strip_prefix("data:") {
            if !data.is_empty() {
                data.push('\n');
            }
            data.push_str(value.trim_start());
        }
    }
}

pub(super) fn print_iwatch_line(data: &str) {
    if data.is_empty() {
        return;
    }
    if let Ok(value) = serde_json::from_str::<Value>(data) {
        println!("{}", format_iwatch_line(&value));
        return;
    }
    println!("{data}");
}

pub(super) fn format_iwatch_line(line: &Value) -> String {
    if let Some(text) = line.as_str() {
        return text.to_string();
    }
    let text = line["text"].as_str().unwrap_or("");
    let source = line["source"].as_str().unwrap_or("");
    let level = line["level"].as_str().unwrap_or("");
    match (source.is_empty(), level.is_empty()) {
        (true, true) => text.to_string(),
        (false, true) => format!("source={source} {text}"),
        (true, false) => format!("level={level} {text}"),
        (false, false) => format!("source={source} level={level} {text}"),
    }
}

pub(super) fn decode_services_body(result: &Value) -> Result<Vec<u8>, Failure> {
    let encoded = result["body_b64"].as_str().unwrap_or("");
    base64::Engine::decode(&base64::engine::general_purpose::STANDARD, encoded)
        .map_err(|error| Failure::new(EXIT_GUEST, format!("invalid guest log body: {error}")))
}

pub(super) fn iwatch_logs_path(sse: bool, query: &LogQuery<'_>) -> String {
    let LogQuery {
        tail,
        q,
        min_level,
        group_field,
        group_value,
        filters,
    } = *query;
    let mut path = if sse {
        "/api/logs/sse".to_string()
    } else {
        "/api/logs".to_string()
    };
    let mut query = Vec::new();
    if sse {
        query.push(format!("tail={tail}"));
    } else {
        query.push(format!("limit={tail}"));
    }
    if let Some(value) = q {
        query.push(format!("q={}", urlencoding_plus(value)));
    }
    if let Some(value) = min_level {
        query.push(format!("minLevel={}", urlencoding_plus(value)));
    }
    if let Some(value) = group_field {
        query.push(format!("groupField={}", urlencoding_plus(value)));
    }
    if let Some(value) = group_value {
        query.push(format!("groupValue={}", urlencoding_plus(value)));
    }
    for (key, value) in filters {
        query.push(format!(
            "filter.{}={}",
            urlencoding_plus(key),
            urlencoding_plus(value)
        ));
    }
    path.push('?');
    path.push_str(&query.join("&"));
    path
}

pub(super) fn urlencoding_plus(value: &str) -> String {
    let mut out = String::new();
    for byte in value.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(byte as char);
            }
            b' ' => out.push('+'),
            _ => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
}

pub(super) fn redact_log_line(line: &str) -> (String, bool) {
    let lower = line.to_ascii_lowercase();
    if lower.contains("password") || lower.contains("chpasswd") || lower.contains("root_password") {
        ("[redacted]".to_string(), true)
    } else {
        (line.to_string(), false)
    }
}

pub(super) fn serial_log_path(id: &str) -> PathBuf {
    logs_dir().join(format!("{}.serial.log", state_file_component(id)))
}

pub(super) fn logs_dir() -> PathBuf {
    if let Some(directory) = std::env::var_os("VZCTL_LOGS_DIR") {
        return PathBuf::from(directory);
    }
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .join("Library/Logs/vzctl")
}
