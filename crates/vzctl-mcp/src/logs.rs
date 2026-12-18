//! Shared bounds and best-effort credential filtering for diagnostic log tails.

use serde_json::{json, Value};
use std::io::{self, Read};
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::os::unix::net::UnixStream;
use std::time::Duration;

const MAX_LINE_BYTES: usize = 4096;
const MAX_TEXT_BYTES: usize = 64 * 1024;
const REDACTED: &str = "[redacted]";

/// The native app publishes its existing copy-safe reports only while opted in.
/// A connection receives one JSON array and closes, without a request or path argument.
pub(crate) fn session_reports() -> io::Result<Vec<String>> {
    const LIMIT: u64 = 32 * 1024;
    let directory = crate::api::vzctl_state_dir().join("mcp/session");
    let meta = directory.symlink_metadata()?;
    let socket = directory.join("errors.sock");
    // SAFETY: geteuid has no arguments or preconditions.
    let uid = unsafe { libc::geteuid() };
    if !meta.is_dir()
        || meta.mode() & 0o077 != 0
        || meta.uid() != uid
        || !socket.symlink_metadata()?.file_type().is_socket()
    {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    let stream = UnixStream::connect(socket)?;
    stream.set_read_timeout(Some(Duration::from_secs(2)))?;
    let mut bytes = Vec::new();
    stream.take(LIMIT + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > LIMIT {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let entries: Vec<String> = serde_json::from_slice(&bytes)?;
    if entries.len() > 100
        || entries
            .iter()
            .any(|entry| entry.len() > 256 || entry.contains(char::is_control))
    {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(entries)
}

fn sensitive(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    [
        "password",
        "passwd",
        "secret",
        "token",
        "authorization",
        "bearer ",
        "vzmcp_",
        "private key",
        "private_key",
        "api_key",
        "api-key",
        "apikey",
        "cookie",
        "x-auth-",
        "access_key",
    ]
    .iter()
    .any(|marker| lower.contains(marker))
        || (lower.contains("://") && lower.contains('@'))
}

/// Keep structured job results usable without forwarding raw process streams.
pub(crate) fn redact_result(value: &mut Value) {
    match value {
        Value::Object(object) => {
            for (key, field) in object {
                if sensitive(key)
                    || matches!(
                        key.as_str(),
                        "stdout" | "stderr" | "env" | "environment" | "credentials"
                    )
                {
                    *field = json!(REDACTED);
                } else {
                    redact_result(field);
                }
            }
        }
        Value::Array(values) => values.iter_mut().for_each(redact_result),
        Value::String(text) => *text = diagnostic_text(text),
        _ => {}
    }
}

/// Inspect the full input before clipping it or applying a caller's search term.
pub(crate) fn diagnostic_text(text: &str) -> String {
    if sensitive(text) {
        return REDACTED.into();
    }
    let mut line = text[..text.floor_char_boundary(MAX_LINE_BYTES)].to_string();
    line.retain(|c| !c.is_control() || c == '\t');
    if text.len() > MAX_LINE_BYTES {
        line.push_str(" [line truncated]");
    }
    line
}

pub(crate) fn validate_filter(tail: usize, query: Option<&str>) -> Result<(), String> {
    if !(1..=500).contains(&tail) {
        return Err("tail must be between 1 and 500".into());
    }
    if query.is_some_and(|text| text.len() > 512) {
        return Err("query must not exceed 512 bytes".into());
    }
    Ok(())
}

/// Protect PEM bodies even when the start or end fell outside the log window.
fn redact_key_blocks(lines: &mut [&str]) {
    let mut start = None;
    for i in 0..lines.len() {
        let line = lines[i];
        if line.contains("PRIVATE KEY-----") {
            if line.contains("-----BEGIN ") {
                start = Some(i);
            } else if line.contains("-----END ") {
                lines[start.take().unwrap_or(0)..=i].fill(REDACTED);
            }
        }
    }
    if let Some(start) = start {
        lines[start..].fill(REDACTED);
    }
}

/// Select the newest matching lines and return them in chronological order.
pub(crate) fn log_tail<'a>(
    lines: impl Iterator<Item = &'a str>,
    tail: usize,
    query: Option<&str>,
) -> Result<Value, String> {
    validate_filter(tail, query)?;
    let query = query.unwrap_or("").trim().to_lowercase();
    let mut selected = Vec::new();
    let mut redacted = 0;
    let mut truncated = false;
    let mut bytes = 0;
    let mut lines: Vec<_> = lines.collect();
    redact_key_blocks(&mut lines);
    for raw in lines.into_iter().rev() {
        let line = diagnostic_text(raw);
        if !query.is_empty() && !line.to_lowercase().contains(&query) {
            continue;
        }
        bytes += line.len() + 1;
        if selected.len() == tail || bytes > MAX_TEXT_BYTES {
            truncated = true;
            break;
        }
        truncated |= raw.len() > MAX_LINE_BYTES;
        if line == REDACTED {
            redacted += 1;
        }
        selected.push(line);
    }
    selected.reverse();
    Ok(json!({ "lines": selected, "redacted": redacted, "truncated": truncated }))
}

pub(crate) fn default_tail() -> usize {
    100
}
