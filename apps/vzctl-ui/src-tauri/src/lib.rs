use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{BufRead, BufReader};
use std::path::{Component, Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;
use tauri::{AppHandle, Emitter};

mod api_proxy;
mod profile;
mod terminal;

static EVENTS_SUBSCRIBED: AtomicBool = AtomicBool::new(false);

fn guest_log_subscriptions() -> &'static Mutex<HashMap<String, Arc<AtomicBool>>> {
    static SUBSCRIPTIONS: OnceLock<Mutex<HashMap<String, Arc<AtomicBool>>>> = OnceLock::new();
    SUBSCRIPTIONS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn register_guest_log_subscription(subscription_id: &str) -> Arc<AtomicBool> {
    let cancelled = Arc::new(AtomicBool::new(false));
    if let Ok(mut subs) = guest_log_subscriptions().lock() {
        subs.insert(subscription_id.to_string(), Arc::clone(&cancelled));
    }
    cancelled
}

fn unregister_guest_log_subscription(subscription_id: &str) {
    if let Ok(mut subs) = guest_log_subscriptions().lock() {
        subs.remove(subscription_id);
    }
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct ApiRequestArgs {
    method: String,
    path: String,
    headers: Option<Vec<(String, String)>>,
    body: Option<String>,
}

#[tauri::command]
async fn api_request(args: ApiRequestArgs) -> Result<api_proxy::ApiResponse, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let response = api_proxy::request(
            &args.method,
            &args.path,
            args.headers.as_deref().unwrap_or(&[]),
            args.body.as_deref(),
        )?;
        maybe_elevate_privileged_dns(&args.method, &args.path, args.body.as_deref(), response)
    })
    .await
    .map_err(|e| format!("api_request task failed: {e}"))?
}

#[tauri::command]
fn subscribe_events(app: AppHandle) -> Result<(), String> {
    if EVENTS_SUBSCRIBED.swap(true, Ordering::SeqCst) {
        return Ok(());
    }
    thread::spawn(move || {
        let result = (|| -> Result<(), String> {
            let stream = api_proxy::open_sse("/v1/events?filter=apply.*,vm.state", None)?;
            let mut reader = BufReader::new(stream);
            let mut line = String::new();
            let mut data = String::new();
            loop {
                line.clear();
                let n = reader
                    .read_line(&mut line)
                    .map_err(|e| format!("sse read: {e}"))?;
                if n == 0 {
                    break;
                }
                let trimmed = line.trim_end_matches(['\r', '\n']);
                if trimmed.is_empty() {
                    if !data.is_empty() {
                        if let Ok(value) = serde_json::from_str::<Value>(&data) {
                            let _ = app.emit("vzctl-event", value);
                        }
                        data.clear();
                    }
                    continue;
                }
                if let Some(payload) = trimmed.strip_prefix("data:") {
                    let payload = payload.trim_start();
                    if !data.is_empty() {
                        data.push('\n');
                    }
                    data.push_str(payload);
                }
            }
            Ok(())
        })();
        if let Err(err) = result {
            eprintln!("vzctl events sse: {err}");
        }
        EVENTS_SUBSCRIBED.store(false, Ordering::SeqCst);
    });
    Ok(())
}

#[tauri::command]
fn subscribe_guest_logs(
    app: AppHandle,
    subscription_id: String,
    path_and_query: String,
    channel: String,
) -> Result<(), String> {
    if subscription_id.is_empty()
        || !subscription_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err("invalid guest log subscription id".into());
    }
    if !channel.starts_with("vzctl-guest-log-")
        || !channel
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'/' || b == b'.')
    {
        return Err("invalid guest log channel".into());
    }
    if !path_and_query.contains("/guest-services/") || !path_and_query.contains("/api/logs/sse") {
        return Err("guest log path must be a guest-services SSE endpoint".into());
    }
    let cancelled = register_guest_log_subscription(&subscription_id);
    thread::spawn(move || {
        let result = (|| -> Result<(), String> {
            let stream = api_proxy::open_sse(&path_and_query, Some(Arc::clone(&cancelled)))?;
            let mut reader = BufReader::new(stream);
            let mut line = String::new();
            let mut event = String::new();
            let mut data = String::new();
            loop {
                if cancelled.load(Ordering::Relaxed) {
                    break;
                }
                line.clear();
                let n = reader
                    .read_line(&mut line)
                    .map_err(|e| format!("guest log sse read: {e}"))?;
                if n == 0 {
                    break;
                }
                if cancelled.load(Ordering::Relaxed) {
                    break;
                }
                let trimmed = line.trim_end_matches(['\r', '\n']);
                if trimmed.is_empty() {
                    if !data.is_empty() {
                        let parsed: Value =
                            serde_json::from_str(&data).unwrap_or(json!({ "text": data }));
                        let _ = app.emit(&channel, json!({ "event": event, "data": parsed }));
                    }
                    event.clear();
                    data.clear();
                    continue;
                }
                if let Some(value) = trimmed.strip_prefix("event:") {
                    event = value.trim().to_string();
                } else if let Some(payload) = trimmed.strip_prefix("data:") {
                    let payload = payload.trim_start();
                    if !data.is_empty() {
                        data.push('\n');
                    }
                    data.push_str(payload);
                }
            }
            Ok(())
        })();
        if let Err(err) = result {
            eprintln!("vzctl guest logs sse: {err}");
        }
        unregister_guest_log_subscription(&subscription_id);
    });
    Ok(())
}

#[tauri::command]
fn unsubscribe_guest_logs(subscription_id: String) -> Result<(), String> {
    if subscription_id.is_empty() {
        return Ok(());
    }
    if let Ok(subs) = guest_log_subscriptions().lock() {
        if let Some(cancelled) = subs.get(&subscription_id) {
            cancelled.store(true, Ordering::Relaxed);
        }
    }
    unregister_guest_log_subscription(&subscription_id);
    Ok(())
}

/// osascript elevation runs as root without SUDO_UID — pass the calling user's uid.
fn bind_helper_elevated_args(args: &[String]) -> Vec<String> {
    let mut out = args.to_vec();
    if out.first().map(String::as_str) != Some("dns")
        || out.get(1).map(String::as_str) != Some("install-bind-helper")
    {
        return out;
    }
    if out.windows(2).any(|pair| pair[0] == "--allow-uid") {
        return out;
    }
    if let Some(uid) = current_uid() {
        out.push("--allow-uid".into());
        out.push(uid.to_string());
    }
    out
}

fn current_uid() -> Option<u32> {
    let output = Command::new("id").arg("-u").output().ok()?;
    if !output.status.success() {
        return None;
    }
    String::from_utf8_lossy(&output.stdout).trim().parse().ok()
}

fn text_needs_dns_elevation(text: &str) -> bool {
    text.contains("Permission denied")
        || text.contains("run this command with sudo")
        || text.contains("os error 13")
        || text.contains("/Library/LaunchDaemons")
        || text.contains("launchctl bootstrap failed")
        || text.contains("/usr/local/libexec/vzctl")
        || text.contains("\"exit_code\":19")
        || text.contains("\"exit_code\": 19")
}

/// Privileged DNS REST routes that the LaunchAgent cannot complete without Admin.
fn is_privileged_dns_route(method: &str, path: &str) -> bool {
    let path = path.split('?').next().unwrap_or(path);
    matches!(
        (method.to_ascii_uppercase().as_str(), path),
        ("POST" | "DELETE", "/v1/dns/resolver") | ("POST", "/v1/dns/bind-helper")
    )
}

fn api_response_needs_elevation(response: &api_proxy::ApiResponse) -> bool {
    if let Ok(value) = serde_json::from_str::<Value>(response.body.trim()) {
        let exit = value.get("exit_code").and_then(|c| c.as_u64());
        let status = value.get("status").and_then(|s| s.as_str());
        if status == Some("ok") || exit == Some(0) {
            return false;
        }
        if exit == Some(19) {
            return true;
        }
        if let Some(msg) = value
            .pointer("/summary/message")
            .and_then(|m| m.as_str())
            .or_else(|| value.get("message").and_then(|m| m.as_str()))
        {
            if text_needs_dns_elevation(msg) {
                return true;
            }
        }
        if let Some(err) = value.pointer("/error/message").and_then(|m| m.as_str()) {
            if text_needs_dns_elevation(err) {
                return true;
            }
        }
        if status == Some("fail") && text_needs_dns_elevation(&response.body) {
            return true;
        }
    }
    if !(response.status == 403 || response.status >= 400) {
        // HTTP 200 fail-envelope already handled above; bare 200 ok → no elevate.
        return text_needs_dns_elevation(&response.body)
            && response.body.contains("\"status\":\"fail\"");
    }
    text_needs_dns_elevation(&response.body)
}

fn maybe_elevate_privileged_dns(
    method: &str,
    path: &str,
    body: Option<&str>,
    response: api_proxy::ApiResponse,
) -> Result<api_proxy::ApiResponse, String> {
    if !is_privileged_dns_route(method, path) || !api_response_needs_elevation(&response) {
        return Ok(response);
    }
    let vzctl = which_vzctl()?;
    let args = elevated_dns_args_from_rest(method, path, body)?;
    let arg_refs: Vec<&str> = args.iter().map(String::as_str).collect();
    match run_elevated(&vzctl, &arg_refs) {
        Ok(elevated) => {
            let body = if elevated.trim().is_empty() {
                response.body
            } else {
                elevated
            };
            Ok(api_proxy::ApiResponse {
                status: 200,
                body,
                content_type: Some("application/json".into()),
                etag: None,
            })
        }
        Err(error) => Err(format!(
            "Admin-Rechte nötig für `{}`.\n\
             Passwort-Dialog abgebrochen oder fehlgeschlagen: {error}\n\n\
             Alternativ:\n  sudo {} {}",
            args.join(" "),
            vzctl.display(),
            args.join(" ")
        )),
    }
}

fn elevated_dns_args_from_rest(
    method: &str,
    path: &str,
    body: Option<&str>,
) -> Result<Vec<String>, String> {
    let path_only = path.split('?').next().unwrap_or(path);
    let query = path.split_once('?').map(|(_, q)| q).unwrap_or("");
    let method = method.to_ascii_uppercase();

    if path_only == "/v1/dns/bind-helper" && method == "POST" {
        return Ok(bind_helper_elevated_args(&[
            "dns".into(),
            "install-bind-helper".into(),
            "--format".into(),
            "json".into(),
        ]));
    }

    if path_only == "/v1/dns/resolver" && matches!(method.as_str(), "POST" | "DELETE") {
        let install = method == "POST";
        let mut args = vec![
            "dns".into(),
            if install {
                "install-resolver".into()
            } else {
                "uninstall-resolver".into()
            },
            "--format".into(),
            "json".into(),
        ];
        let (config, project) = resolver_scope_from_rest(body, query);
        if let Some(config) = config {
            args.push("--config".into());
            args.push(config);
        }
        if let Some(project) = project {
            args.push("--project".into());
            args.push(project);
        }
        if !args
            .windows(2)
            .any(|w| w[0] == "--config" || w[0] == "--project")
        {
            return Err("dns resolver elevation needs config or project".into());
        }
        return Ok(args);
    }

    Err(format!("unsupported privileged DNS route {method} {path}"))
}

fn resolver_scope_from_rest(body: Option<&str>, query: &str) -> (Option<String>, Option<String>) {
    let mut config = None;
    let mut project = None;
    if let Some(body) = body {
        if let Ok(value) = serde_json::from_str::<Value>(body) {
            config = value
                .get("config")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            project = value
                .get("project")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(str::to_string);
        }
    }
    for pair in query.split('&').filter(|p| !p.is_empty()) {
        let mut parts = pair.splitn(2, '=');
        let key = parts.next().unwrap_or("");
        let raw = parts.next().unwrap_or("");
        let value = urlencoding_decode(raw);
        if value.is_empty() {
            continue;
        }
        match key {
            "config" if config.is_none() => config = Some(value),
            "project" if project.is_none() => project = Some(value),
            _ => {}
        }
    }
    (config, project)
}

fn urlencoding_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b'%' if i + 2 < bytes.len() => {
                let hex = &input[i + 1..i + 3];
                if let Ok(v) = u8::from_str_radix(hex, 16) {
                    out.push(v);
                    i += 3;
                } else {
                    out.push(bytes[i]);
                    i += 1;
                }
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn run_elevated(vzctl: &Path, args: &[&str]) -> Result<String, String> {
    let shell = shell_join(vzctl, args);
    let script = format!(
        "do shell script \"{}\" with administrator privileges",
        escape_applescript(&shell)
    );
    let output = Command::new("osascript")
        .args(["-e", &script])
        .output()
        .map_err(|e| format!("osascript: {e}"))?;
    if output.status.success() {
        Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
    } else {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        Err(if stderr.is_empty() {
            format!("exit {}", output.status)
        } else {
            stderr
        })
    }
}

fn shell_join(vzctl: &Path, args: &[&str]) -> String {
    std::iter::once(vzctl.to_string_lossy().as_ref())
        .chain(args.iter().copied())
        .map(shell_quote)
        .collect::<Vec<_>>()
        .join(" ")
}

fn shell_quote(value: &str) -> String {
    if value.is_empty() {
        return "''".into();
    }
    if value
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || "/._-:@+=".contains(c))
    {
        value.to_string()
    } else {
        format!("'{}'", value.replace('\'', "'\\''"))
    }
}

fn escape_applescript(value: &str) -> String {
    value.replace('\\', "\\\\").replace('"', "\\\"")
}

#[tauri::command]
async fn open_url(url: String) -> Result<(), String> {
    if !(url.starts_with("https://") || url.starts_with("http://")) {
        return Err("only http(s) URLs are allowed".into());
    }
    if url.chars().any(|c| c.is_control()) {
        return Err("url contains control characters".into());
    }
    tauri::async_runtime::spawn_blocking(move || {
        let status = Command::new("open")
            .arg(&url)
            .status()
            .map_err(|e| format!("open url: {e}"))?;
        if status.success() {
            Ok(())
        } else {
            Err(format!("open failed ({status})"))
        }
    })
    .await
    .map_err(|e| format!("open_url task failed: {e}"))?
}

fn which_vzctl() -> Result<PathBuf, String> {
    if let Ok(path) = std::env::var("VZCTL_BIN") {
        return Ok(PathBuf::from(path));
    }
    which("vzctl").or_else(|_| {
        let candidates = [
            PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../target/debug/vzctl"),
            PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../target/release/vzctl"),
            PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".local/bin/vzctl"),
        ];
        candidates
            .into_iter()
            .find(|path| path.exists())
            .ok_or_else(|| "vzctl not found on PATH; set VZCTL_BIN".into())
    })
}

fn which(bin: &str) -> Result<PathBuf, String> {
    let output = Command::new("which")
        .arg(bin)
        .output()
        .map_err(|e| e.to_string())?;
    if output.status.success() {
        Ok(PathBuf::from(
            String::from_utf8_lossy(&output.stdout).trim(),
        ))
    } else {
        Err(format!("{bin} not found"))
    }
}

/// Resolves `path` and ensures it stays inside the vzctl state directory
/// (lexically and after resolving symlinks of the deepest existing ancestor).
/// The UI only reads/writes host secrets under `$VZCTL_STATE_DIR/config/`.
fn state_scoped_path(path: &str, state_dir: &Path) -> Result<PathBuf, String> {
    let candidate = PathBuf::from(path);
    if !candidate.is_absolute() {
        return Err("path must be absolute".into());
    }
    if candidate
        .components()
        .any(|c| matches!(c, Component::ParentDir | Component::CurDir))
    {
        return Err("path must not contain . or .. components".into());
    }
    let root = state_dir
        .canonicalize()
        .unwrap_or_else(|_| state_dir.to_path_buf());
    let allowed = |p: &Path| p.starts_with(&root) || p.starts_with(state_dir);
    if !allowed(&candidate) {
        return Err("path is outside the vzctl state directory".into());
    }
    let mut existing = candidate.as_path();
    while !existing.exists() {
        match existing.parent() {
            Some(parent) => existing = parent,
            None => break,
        }
    }
    if let Ok(resolved) = existing.canonicalize() {
        if !resolved.starts_with(&root) && !state_dir.starts_with(&resolved) {
            return Err("path resolves outside the vzctl state directory".into());
        }
    }
    Ok(candidate)
}

fn write_secret_file_blocking(path: &Path, contents: &str) -> Result<(), String> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("mkdir {}: {e}", parent.display()))?;
    }
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(path)
        .map_err(|e| format!("write {}: {e}", path.display()))?;
    file.write_all(contents.as_bytes())
        .map_err(|e| format!("write {}: {e}", path.display()))?;
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
            .map_err(|e| format!("chmod {}: {e}", path.display()))?;
    }
    Ok(())
}

#[tauri::command]
async fn write_secret_file(path: String, contents: String) -> Result<(), String> {
    tauri::async_runtime::spawn_blocking(move || {
        let target = state_scoped_path(&path, &terminal::vzctl_state_dir_path())?;
        write_secret_file_blocking(&target, &contents)
    })
    .await
    .map_err(|e| format!("write_secret_file task failed: {e}"))?
}

#[tauri::command]
async fn path_exists(path: String) -> Result<bool, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let target = state_scoped_path(&path, &terminal::vzctl_state_dir_path())?;
        Ok(target.exists())
    })
    .await
    .map_err(|e| format!("path_exists task failed: {e}"))?
}

#[tauri::command]
fn vzctl_state_dir() -> Result<String, String> {
    Ok(terminal::vzctl_state_dir_string())
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(terminal::TerminalState::new())
        .invoke_handler(tauri::generate_handler![
            api_request,
            profile::export_ui_profile,
            subscribe_events,
            subscribe_guest_logs,
            unsubscribe_guest_logs,
            open_url,
            write_secret_file,
            path_exists,
            vzctl_state_dir,
            terminal::terminal_open_attach,
            terminal::terminal_open_exec,
            terminal::terminal_write,
            terminal::terminal_resize,
            terminal::terminal_close,
        ])
        .run(tauri::generate_context!())
        .expect("error while running vzctl-ui");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn state_scoped_path_rejects_escapes() {
        let root = std::env::temp_dir().join(format!("vzctl-ui-scope-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("config")).unwrap();
        let inside = root.join("config/oidc/client-secret");
        assert!(state_scoped_path(inside.to_str().unwrap(), &root).is_ok());
        assert!(state_scoped_path("/etc/passwd", &root).is_err());
        assert!(state_scoped_path("relative/path", &root).is_err());
        let dotdot = format!("{}/config/../../escape", root.display());
        assert!(state_scoped_path(&dotdot, &root).is_err());
        let outside = std::env::temp_dir().join(format!("vzctl-ui-out-{}", std::process::id()));
        std::fs::create_dir_all(&outside).unwrap();
        std::os::unix::fs::symlink(&outside, root.join("link")).unwrap();
        let via_link = root.join("link/secret");
        assert!(state_scoped_path(via_link.to_str().unwrap(), &root).is_err());
        let _ = std::fs::remove_dir_all(&root);
        let _ = std::fs::remove_dir_all(&outside);
    }

    #[test]
    fn writes_secret_with_owner_only_mode() {
        use std::os::unix::fs::PermissionsExt;
        let root = std::env::temp_dir().join(format!("vzctl-ui-secret-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let path = root.join("config/oidc/client-secret");
        write_secret_file_blocking(&path, "s3cret\n").unwrap();
        let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "s3cret\n");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn privileged_dns_routes_map_to_cli_args() {
        assert!(is_privileged_dns_route(
            "post",
            "/v1/dns/resolver?project=a"
        ));
        assert!(!is_privileged_dns_route("GET", "/v1/dns/resolver"));
        let args =
            elevated_dns_args_from_rest("DELETE", "/v1/dns/resolver?project=edge%2Ddmz", None)
                .unwrap();
        assert_eq!(
            args,
            vec![
                "dns",
                "uninstall-resolver",
                "--format",
                "json",
                "--project",
                "edge-dmz"
            ]
        );
        assert!(elevated_dns_args_from_rest("POST", "/v1/dns/resolver", None).is_err());
    }

    #[test]
    fn shell_quote_escapes_single_quotes() {
        assert_eq!(shell_quote("a b'c"), "'a b'\\''c'");
        assert_eq!(shell_quote("/usr/bin/vzctl"), "/usr/bin/vzctl");
    }
}
