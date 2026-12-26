//! Credential filtering shared by the CLI and MCP log readers.

pub(crate) const MAX_LINE_BYTES: usize = 4096;
pub(crate) const REDACTED: &str = "[redacted]";

pub(crate) fn sensitive(text: &str) -> bool {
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

/// Protect PEM bodies even when the start or end fell outside the log window.
pub(crate) fn redact_key_blocks(lines: &mut [&str]) {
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
