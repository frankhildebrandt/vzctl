use super::*;
use base64::{engine::general_purpose::STANDARD, Engine};
use sha2::{Digest, Sha256};
use std::io::Read;

pub(super) fn exec_vm(
    id: &str,
    cmd: &[String],
    cwd: Option<&str>,
    env: &BTreeMap<String, String>,
    timeout_ms: u64,
    socket_path: &Path,
) -> Result<Value, Failure> {
    let outcome = guest_exec(id, cmd, cwd, env, timeout_ms, socket_path)?;
    Ok(exec_envelope(id, cmd, &outcome))
}

pub(super) fn exec_envelope(id: &str, cmd: &[String], outcome: &ExecOutcome) -> Value {
    json!({
        "apiVersion": API_VERSION,
        "command": "vm.exec",
        "status": if outcome.exit == 0 { "ok" } else { "fail" },
        "exit_code": outcome.exit,
        "summary": {
            "message": format!("exit {}", outcome.exit),
            "vm_id": id,
            "exit": outcome.exit,
            "truncated": outcome.truncated,
        },
        "exec": {
            "cmd": cmd,
            "exit": outcome.exit,
            "stdout": outcome.stdout,
            "stderr": outcome.stderr,
            "truncated": outcome.truncated,
        },
    })
}

pub(super) fn exec_tty_vm(
    id: &str,
    cmd: &[String],
    cwd: Option<&str>,
    env: &BTreeMap<String, String>,
    socket_path: &Path,
) -> Result<Value, Failure> {
    let (cols, rows) = terminal_winsize();
    let mut params = json!({
        "vm_id": id,
        "cmd": cmd,
        "cols": cols,
        "rows": rows,
    });
    if let Some(cwd) = cwd {
        params["cwd"] = json!(cwd);
    }
    params["env"] = json!(tty_exec_env(env));
    let result = rpc(socket_path, "vm.exec_tty", params)?;
    let path = result["socket"]
        .as_str()
        .ok_or_else(|| Failure::new(EXIT_SUPERVISOR, "vm.exec_tty missing socket path"))?;
    let mut stream = UnixStream::connect(path).map_err(|error| {
        Failure::new(EXIT_SUPERVISOR, format!("exec tty socket {path}: {error}"))
    })?;
    eprintln!("attached to {id} exec tty (Ctrl-P Ctrl-Q to detach)");
    let mut resize = [0_u8; 4];
    resize[0..2].copy_from_slice(&cols.to_le_bytes());
    resize[2..4].copy_from_slice(&rows.to_le_bytes());
    write_mux_frame(&mut stream, MUX_RESIZE, &resize)?;
    let exit = mux_tty_session(&mut stream)?;
    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.exec",
        "status": if exit == 0 { "ok" } else { "fail" },
        "exit_code": exit,
        "summary": {
            "message": format!("exit {exit}"),
            "vm_id": id,
            "exit": exit,
            "tty": true,
        },
        "exec": {
            "cmd": cmd,
            "exit": exit,
            "tty": true,
        },
    }))
}

pub(super) const DEFAULT_TTY_TERM: &str = "xterm-256color";

/// Guest terminfo rarely includes host types like xterm-ghostty; keep a
/// portable default unless the caller set TERM explicitly.
pub(super) fn tty_exec_env(env: &BTreeMap<String, String>) -> BTreeMap<String, String> {
    let mut out = env.clone();
    let missing = out
        .get("TERM")
        .map(|value| value.is_empty())
        .unwrap_or(true);
    if missing {
        out.insert("TERM".into(), DEFAULT_TTY_TERM.into());
    }
    out
}

pub(super) fn transfer_vm(
    id: &str,
    src: &TransferPath,
    dst: &TransferPath,
    socket_path: &Path,
) -> Result<Value, Failure> {
    match (src, dst) {
        (TransferPath::Host(host), TransferPath::Guest(guest)) => {
            let mut bytes = Vec::new();
            File::open(host)
                .and_then(|file| {
                    file.take((TRANSFER_MAX_BYTES + 1) as u64)
                        .read_to_end(&mut bytes)
                })
                .map_err(|error| {
                    Failure::new(
                        EXIT_INVALID_INPUT,
                        format!("read {}: {error}", host.display()),
                    )
                })?;
            if bytes.len() > TRANSFER_MAX_BYTES {
                return Err(transfer_too_large());
            }
            let result = rpc(
                socket_path,
                "vm.exec",
                json!({
                    "vm_id": id,
                    // The agent decodes stdin. Echoing binary data back through
                    // a JSON string can exceed its frame limit even on success.
                    "cmd": ["sh", "-c", r#"cat > "$1""#, "vzctl-transfer", guest],
                    "timeout_ms": 30_000,
                    "stdin_b64": STANDARD.encode(&bytes),
                }),
            )?;
            if result["exit"].as_u64().unwrap_or(1) != 0
                || result["truncated"].as_bool().unwrap_or(false)
            {
                return Err(Failure::new(
                    EXIT_GUEST,
                    format!(
                        "push failed: {}",
                        result["stderr"].as_str().unwrap_or("guest exec error")
                    ),
                ));
            }
            Ok(transfer_envelope(
                id,
                "push",
                &host.display().to_string(),
                guest,
                bytes.len(),
            ))
        }
        (TransferPath::Guest(guest), TransferPath::Host(host)) => {
            let bytes = pull_bytes(id, guest, socket_path)?;
            if let Some(parent) = host.parent() {
                if !parent.as_os_str().is_empty() {
                    fs::create_dir_all(parent).map_err(|error| {
                        Failure::new(
                            EXIT_INVALID_INPUT,
                            format!("create {}: {error}", parent.display()),
                        )
                    })?;
                }
            }
            fs::write(host, &bytes).map_err(|error| {
                Failure::new(
                    EXIT_INVALID_INPUT,
                    format!("write {}: {error}", host.display()),
                )
            })?;
            Ok(transfer_envelope(
                id,
                "pull",
                guest,
                &host.display().to_string(),
                bytes.len(),
            ))
        }
        _ => Err(Failure::new(
            EXIT_INVALID_INPUT,
            "vm transfer requires one host path and one <id>:<guest-path>",
        )),
    }
}

fn transfer_too_large() -> Failure {
    Failure::new(
        EXIT_UNAVAILABLE,
        format!(
            "transfer exceeds {} KiB agent limit; use virtiofs for larger files",
            TRANSFER_MAX_BYTES / 1024
        ),
    )
}

// A base64-encoded 256 KiB file exceeds the agent's 256 KiB stdout cap.
// Read one extra byte to distinguish an exact half from a longer file.
// For a second read, compare the assembled bytes against the guest's complete
// bounded read so changes between requests cannot splice two file versions.
fn pull_bytes(id: &str, guest: &str, socket_path: &Path) -> Result<Vec<u8>, Failure> {
    const HALF: usize = TRANSFER_MAX_BYTES / 2;
    let read = |offset: usize| -> Result<String, Failure> {
        // POSIX sh has no portable pipefail. Report upstream failures on
        // stderr and reject them even if the last pipeline command succeeds.
        let script = r#"
file=$1 limit=$2
prefix() { head -c "$limit" < "$file" || echo 'read failed' >&2; }
if [ "$3" = 0 ]; then
    prefix | base64
else
    prefix | sha256sum || exit 1
    prefix | { tail -c "+$(($3 + 1))" || echo 'tail failed' >&2; } | base64
fi"#;
        let limit = offset + HALF + 1;
        let mut result = rpc(
            socket_path,
            "vm.exec",
            json!({
                "vm_id": id,
                "cmd": ["sh", "-c", script, "vzctl-transfer", guest, limit.to_string(), offset.to_string()],
                "timeout_ms": 30_000,
            }),
        )?;
        let stderr = result["stderr"].as_str().unwrap_or("guest exec error");
        if result["exit"] != 0 || !stderr.is_empty() {
            return Err(Failure::new(EXIT_GUEST, format!("pull failed: {stderr}")));
        }
        if result["truncated"] != false {
            return Err(Failure::new(
                EXIT_UNAVAILABLE,
                "incomplete guest file response",
            ));
        }
        match result["stdout"].take() {
            Value::String(text) => Ok(text),
            _ => Err(Failure::new(EXIT_GUEST, "missing guest file data")),
        }
    };
    let decode = |text: &str| {
        STANDARD
            .decode(text.split_ascii_whitespace().collect::<String>())
            .map_err(|error| Failure::new(EXIT_GUEST, format!("invalid guest base64: {error}")))
    };
    let mut bytes = decode(&read(0)?)?;
    if bytes.len() <= HALF {
        return Ok(bytes);
    }
    if bytes.len() != HALF + 1 {
        return Err(Failure::new(EXIT_GUEST, "invalid guest file block size"));
    }
    let rest = read(HALF)?;
    let (checksum, encoded) = rest
        .split_once('\n')
        .ok_or_else(|| Failure::new(EXIT_GUEST, "missing guest file checksum"))?;
    let tail = decode(encoded)?;
    if tail.len() > HALF {
        return Err(transfer_too_large());
    }
    let extra = bytes.pop();
    bytes.extend_from_slice(&tail);
    let digest = hex::encode(Sha256::digest(&bytes));
    if extra != tail.first().copied() || checksum.split_ascii_whitespace().next() != Some(&digest) {
        return Err(Failure::new(
            EXIT_GUEST,
            "guest file changed during transfer",
        ));
    }
    Ok(bytes)
}

pub(super) fn transfer_envelope(
    id: &str,
    direction: &str,
    src: &str,
    dst: &str,
    bytes: usize,
) -> Value {
    json!({
        "apiVersion": API_VERSION,
        "command": "vm.transfer",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": format!("copied {bytes} bytes ({direction})"),
            "vm_id": id,
            "change": "copied",
            "bytes": bytes,
            "direction": direction,
        },
        "transfer": {
            "src": src,
            "dst": dst,
            "bytes": bytes,
            "direction": direction,
            "truncated": false,
        },
    })
}

/// Lists or controls guest units through the agent.
///
/// Only an agent without systemd support falls back to `systemctl` via exec; a
/// failed agent operation is reported as is instead of being run a second time.
pub(super) fn services_vm(
    id: &str,
    action: &ServicesAction,
    unit_type: &str,
    all: bool,
    socket_path: &Path,
) -> Result<Value, Failure> {
    if let ServicesAction::Status(unit) | ServicesAction::Control { unit, .. } = action {
        validate_systemd_unit(unit)?;
    }
    let status = rpc(
        socket_path,
        "vm.agent.systemd.status",
        json!({ "vm_id": id }),
    )
    .and_then(|status| {
        if status["available"].as_bool() == Some(true) {
            Ok(status)
        } else {
            Err(Failure::new(
                EXIT_UNAVAILABLE,
                "systemd is not available on this guest",
            ))
        }
    });
    match status {
        Ok(status) => {
            services_vm_agent(id, action, unit_type, all, &status["version"], socket_path)
        }
        Err(unavailable) => {
            services_vm_exec_fallback(id, action, unit_type, all, socket_path, unavailable)
        }
    }
}

fn services_vm_agent(
    id: &str,
    action: &ServicesAction,
    unit_type: &str,
    all: bool,
    version: &Value,
    socket_path: &Path,
) -> Result<Value, Failure> {
    let mut out = json!({
        "apiVersion": API_VERSION,
        "command": "vm.services",
        "status": "ok",
        "exit_code": 0,
        "systemd": {
            "available": true,
            "version": version,
        },
    });
    match action {
        ServicesAction::List => {
            let mut params = json!({ "vm_id": id, "type": unit_type });
            if all {
                params["all"] = json!(true);
            }
            let result = rpc(socket_path, "vm.agent.systemd.list", params)?;
            out["units"] = result.get("units").cloned().unwrap_or_else(|| json!([]));
        }
        ServicesAction::Status(unit) => {
            let result = rpc(
                socket_path,
                "vm.agent.systemd.show",
                json!({ "vm_id": id, "unit": unit }),
            )?;
            out["unit"] = result.get("unit").cloned().unwrap_or_else(|| json!({}));
        }
        ServicesAction::Control { verb, unit } => {
            rpc(
                socket_path,
                "vm.agent.systemd.control",
                json!({ "vm_id": id, "unit": unit, "action": verb }),
            )?;
            out["control"] = json!({
                "unit": unit,
                "action": verb,
                "ok": true,
            });
        }
    }
    Ok(out)
}

fn services_vm_exec_fallback(
    id: &str,
    action: &ServicesAction,
    unit_type: &str,
    all: bool,
    socket_path: &Path,
    unavailable: Failure,
) -> Result<Value, Failure> {
    let cmd = match action {
        ServicesAction::Status(_) => return Err(unavailable),
        ServicesAction::List => {
            let mut argv = vec![
                "systemctl".to_string(),
                "list-units".to_string(),
                format!("--type={unit_type}"),
                "--no-pager".to_string(),
                "--plain".to_string(),
            ];
            if all {
                argv.push("--all".to_string());
            }
            argv
        }
        ServicesAction::Control { verb, unit } => ["sudo", "-n", "systemctl", verb, unit]
            .map(str::to_string)
            .to_vec(),
    };
    let mut out = exec_vm(id, &cmd, None, &BTreeMap::new(), 30_000, socket_path)?;
    out["command"] = json!("vm.services");
    out["systemd"] = json!({ "available": out["exec"]["exit"] == 0 });
    out["services"] = out["exec"].clone();
    Ok(out)
}

pub(super) fn validate_systemd_unit(unit: &str) -> Result<(), Failure> {
    if unit.is_empty() || unit.len() > 256 || unit.contains(';') || unit.contains("..") {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            "invalid systemd unit name",
        ));
    }
    Ok(())
}

pub(super) fn guest_ps_vm(id: &str, socket_path: &Path) -> Result<Value, Failure> {
    // `|| true` keeps agent one-shot exec from mapping non-zero `ps` to exec_failed.
    let cmd = [
        "sh",
        "-c",
        "ps -A -o pid= -o user= -o pcpu= -o pmem= -o args= 2>/dev/null || true",
    ]
    .into_iter()
    .map(str::to_string)
    .collect::<Vec<_>>();
    let envelope = exec_vm(id, &cmd, None, &BTreeMap::new(), 30_000, socket_path)?;
    let stdout = envelope["exec"]["stdout"].as_str().unwrap_or("");
    let processes = stdout
        .lines()
        .filter(|line| !line.trim().is_empty())
        .map(|line| {
            let parts = line.split_whitespace().collect::<Vec<_>>();
            if parts.len() >= 5 {
                json!({
                    "pid": parts[0].parse::<u64>().unwrap_or(0),
                    "user": parts[1],
                    "pcpu": parts[2],
                    "pmem": parts[3],
                    "args": parts[4..].join(" "),
                })
            } else {
                json!({ "raw": line })
            }
        })
        .collect::<Vec<_>>();
    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.ps",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": format!("{} process(es)", processes.len()),
            "vm_id": id,
            "processes": processes.len(),
        },
        "processes": processes,
        "exec": envelope["exec"].clone(),
    }))
}
