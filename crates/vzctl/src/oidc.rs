//! Embedded Dex OIDC CLI (v0.2 / #46) + OIDC uplink federator.

use crate::config::OidcUplink;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs;
#[cfg(test)]
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

const API_VERSION: &str = "vzctl.dev/v1";
use crate::exit::{EXIT_SUPERVISOR, EXIT_USAGE};
const DEFAULT_SCOPES: &[&str] = &["openid", "profile", "email"];

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Format {
    Human,
    Json,
}

/// Host-wide uplink defaults under Application Support.
#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct HostOidcConfig {
    #[serde(default)]
    pub(crate) uplink: Option<OidcUplink>,
}

/// Fully resolved uplink ready for Dex `connectors:`.
#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct ResolvedUplink {
    pub(crate) uplink_type: crate::config::OidcUplinkType,
    /// Set for `type: oidc`.
    pub(crate) issuer: Option<String>,
    /// Set for `type: microsoft` (Entra tenant).
    pub(crate) tenant: Option<String>,
    pub(crate) client_id: String,
    pub(crate) client_secret: String,
    pub(crate) scopes: Vec<String>,
    pub(crate) get_user_info: bool,
    pub(crate) source: UplinkSource,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum UplinkSource {
    Host,
    Project,
    Merged,
}

impl UplinkSource {
    fn as_str(self) -> &'static str {
        match self {
            Self::Host => "host",
            Self::Project => "project",
            Self::Merged => "merged",
        }
    }
}

pub(crate) fn command(
    args: impl Iterator<Item = String>,
    state_dir: &Path,
    _socket: &Path,
) -> ExitCode {
    let args = args.collect::<Vec<_>>();
    let requested = if args
        .windows(2)
        .any(|pair| pair[0] == "--format" && pair[1] == "json")
    {
        Format::Json
    } else {
        Format::Human
    };
    let mut iter = args.into_iter();
    let Some(subcommand) = iter.next() else {
        usage();
        return ExitCode::from(EXIT_USAGE);
    };
    match subcommand.as_str() {
        "status" => {
            let rest = iter.collect::<Vec<_>>();
            let show_password = rest.iter().any(|arg| arg == "--show-password");
            match parse_format(rest.into_iter().filter(|arg| arg != "--show-password")) {
                Ok(format) => status(format, state_dir, show_password),
                Err(message) => emit_failure(requested, "oidc.status", EXIT_USAGE, message),
            }
        }
        "clients" => match parse_format(iter) {
            Ok(format) => clients(format, state_dir),
            Err(message) => emit_failure(requested, "oidc.clients", EXIT_USAGE, message),
        },
        "token" => emit_failure(
            requested,
            "oidc.token",
            EXIT_USAGE,
            "vzctl oidc token: use Auth Code + PKCE via browser against the issuer".into(),
        ),
        "-h" | "--help" | "help" => {
            usage();
            ExitCode::from(EXIT_USAGE)
        }
        other => emit_failure(
            requested,
            "oidc",
            EXIT_USAGE,
            format!("unknown oidc subcommand: {other}"),
        ),
    }
}

fn usage() {
    eprintln!(
        "usage: vzctl oidc status [--project P] [--show-password] [--format human|json]
       vzctl oidc clients [--project P] [--format human|json]
       vzctl oidc token [--client ID]"
    );
}

fn parse_format(
    mut args: impl Iterator<Item = String>,
) -> Result<(Format, Option<String>), String> {
    let mut format = Format::Human;
    let mut project = None;
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--format" => {
                format = match args.next().as_deref() {
                    Some("human") => Format::Human,
                    Some("json") => Format::Json,
                    Some(value) => return Err(format!("unsupported format: {value}")),
                    None => return Err("--format requires human or json".into()),
                };
            }
            "--project" => {
                project = Some(
                    args.next()
                        .filter(|v| !v.is_empty())
                        .ok_or_else(|| "--project requires a value".to_string())?,
                );
            }
            other => return Err(format!("unexpected argument: {other}")),
        }
    }
    Ok((format, project))
}

pub(crate) fn project_oidc_dir(state_dir: &Path, project: &str) -> PathBuf {
    state_dir.join("projects").join(project).join("oidc")
}

pub(crate) fn clients_path(state_dir: &Path, project: &str) -> PathBuf {
    project_oidc_dir(state_dir, project).join("clients.json")
}

pub(crate) fn host_uplink_path(state_dir: &Path) -> PathBuf {
    state_dir.join("config").join("oidc-uplink.yaml")
}

pub(crate) fn host_oidc_dir(state_dir: &Path) -> PathBuf {
    state_dir.join("config").join("oidc")
}

pub(crate) fn host_secret_path(state_dir: &Path) -> PathBuf {
    host_oidc_dir(state_dir).join("client-secret")
}

/// Load host-wide uplink defaults (missing file → None).
pub(crate) fn load_host_uplink(state_dir: &Path) -> Result<Option<OidcUplink>, String> {
    let path = host_uplink_path(state_dir);
    if !path.exists() {
        return Ok(None);
    }
    let raw = fs::read_to_string(&path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let host: HostOidcConfig =
        serde_yaml::from_str(&raw).map_err(|e| format!("parse {}: {e}", path.display()))?;
    Ok(host.uplink)
}

/// Merge host defaults with optional project override; resolve secret from files.
pub(crate) fn merge_uplink(
    state_dir: &Path,
    project: &str,
    host: Option<&OidcUplink>,
    project_uplink: Option<&OidcUplink>,
) -> Result<Option<ResolvedUplink>, String> {
    use crate::config::OidcUplinkType;

    if host.is_none() && project_uplink.is_none() {
        return Ok(None);
    }

    let source = match (host.is_some(), project_uplink.is_some()) {
        (true, true) => UplinkSource::Merged,
        (true, false) => UplinkSource::Host,
        (false, true) => UplinkSource::Project,
        (false, false) => unreachable!(),
    };

    let uplink_type = project_uplink
        .and_then(|u| u.uplink_type)
        .or_else(|| host.and_then(|u| u.uplink_type))
        .unwrap_or_default();

    let issuer = pick_str(
        project_uplink.and_then(|u| u.issuer.as_deref()),
        host.and_then(|u| u.issuer.as_deref()),
    );
    let tenant = pick_str(
        project_uplink.and_then(|u| u.tenant.as_deref()),
        host.and_then(|u| u.tenant.as_deref()),
    );
    let client_id = pick_str(
        project_uplink.and_then(|u| u.client_id.as_deref()),
        host.and_then(|u| u.client_id.as_deref()),
    );
    let default_scopes: Vec<String> = match uplink_type {
        OidcUplinkType::Oidc => DEFAULT_SCOPES.iter().map(|s| (*s).to_string()).collect(),
        OidcUplinkType::Github => vec!["read:user".into(), "user:email".into()],
        OidcUplinkType::Microsoft => {
            vec!["openid".into(), "profile".into(), "email".into()]
        }
        OidcUplinkType::Discord => vec!["identify".into(), "email".into()],
    };
    let scopes = project_uplink
        .and_then(|u| u.scopes.clone())
        .or_else(|| host.and_then(|u| u.scopes.clone()))
        .unwrap_or(default_scopes);
    let get_user_info = project_uplink
        .and_then(|u| u.get_user_info)
        .or_else(|| host.and_then(|u| u.get_user_info))
        .unwrap_or(true);

    let client_id = client_id.ok_or_else(|| {
        "oidc uplink incomplete: clientID required (set host defaults or oidc.uplink.clientID)"
            .to_string()
    })?;

    let issuer = match uplink_type {
        OidcUplinkType::Oidc => {
            let issuer = issuer.ok_or_else(|| {
                "oidc uplink incomplete: issuer required for type: oidc".to_string()
            })?;
            if !issuer.starts_with("https://") {
                return Err(format!(
                    "oidc uplink issuer must be https:// (got {issuer:?})"
                ));
            }
            Some(issuer)
        }
        _ => None,
    };

    let tenant = match uplink_type {
        OidcUplinkType::Microsoft => Some(tenant.unwrap_or_else(|| "common".into())),
        _ => tenant,
    };

    // Project secret wins when set and not "host"; otherwise use canonical host secret.
    let secret_path = resolve_secret_path(
        state_dir,
        project,
        project_uplink.and_then(|u| u.client_secret_file.as_deref()),
    )?;
    let client_secret = fs::read_to_string(&secret_path)
        .map_err(|e| format!("read uplink secret {}: {e}", secret_path.display()))?
        .trim()
        .to_string();
    if client_secret.is_empty() {
        return Err(format!(
            "oidc uplink secret file is empty: {}",
            secret_path.display()
        ));
    }

    Ok(Some(ResolvedUplink {
        uplink_type,
        issuer,
        tenant,
        client_id,
        client_secret,
        scopes,
        get_user_info,
        source,
    }))
}

fn pick_str(project: Option<&str>, host: Option<&str>) -> Option<String> {
    project
        .filter(|s| !s.is_empty())
        .or(host.filter(|s| !s.is_empty()))
        .map(|s| s.to_string())
}

fn resolve_secret_path(
    state_dir: &Path,
    project: &str,
    project_secret_ref: Option<&str>,
) -> Result<PathBuf, String> {
    match project_secret_ref {
        None | Some("") | Some("host") => {
            let path = host_secret_path(state_dir);
            if !path.exists() {
                return Err(format!(
                    "oidc uplink secret missing: {} (configure host client secret in Settings)",
                    path.display()
                ));
            }
            Ok(path)
        }
        Some(rel) if Path::new(rel).is_absolute() => {
            let path = PathBuf::from(rel);
            if !path.exists() {
                return Err(format!("oidc uplink secret missing: {}", path.display()));
            }
            Ok(path)
        }
        Some(rel) => {
            let path = project_oidc_dir(state_dir, project).join(rel);
            if !path.exists() {
                return Err(format!(
                    "oidc uplink secret missing: {} (or set clientSecretFile: host)",
                    path.display()
                ));
            }
            Ok(path)
        }
    }
}

fn status(
    format_project: (Format, Option<String>),
    state_dir: &Path,
    show_password: bool,
) -> ExitCode {
    let (format, project) = format_project;
    // vz-edge owns IdP children under runtime/edge/oidc/{project}/.
    let (runtime, resolved_project) = resolve_oidc_runtime(state_dir, project.as_deref());
    let running = read_live_oidc_pid(&runtime);

    let host = match load_host_uplink(state_dir) {
        Ok(v) => v,
        Err(e) => return emit_failure(format, "oidc.status", EXIT_SUPERVISOR, e),
    };

    let project_for_uplink = resolved_project.as_deref().or(project.as_deref());
    let uplink_summary = match project_for_uplink {
        Some(project_name) => {
            // Project YAML is not loaded here; report host + whether project secret exists.
            match merge_uplink(state_dir, project_name, host.as_ref(), None) {
                Ok(Some(resolved)) => json!({
                    "configured": true,
                    "type": uplink_type_str(resolved.uplink_type),
                    "issuer": resolved.issuer,
                    "tenant": resolved.tenant,
                    "clientID": resolved.client_id,
                    "source": resolved.source.as_str(),
                    "scopes": resolved.scopes,
                    "getUserInfo": resolved.get_user_info,
                }),
                Ok(None) => json!({ "configured": false }),
                Err(e) => json!({
                    "configured": host.is_some(),
                    "error": e,
                    "hostType": host.as_ref().map(|u| uplink_type_str(u.uplink_type.unwrap_or_default())),
                    "hostIssuer": host.as_ref().and_then(|u| u.issuer.clone()),
                    "hostClientID": host.as_ref().and_then(|u| u.client_id.clone()),
                }),
            }
        }
        None => match &host {
            Some(u) => json!({
                "configured": true,
                "type": uplink_type_str(u.uplink_type.unwrap_or_default()),
                "issuer": u.issuer,
                "tenant": u.tenant,
                "clientID": u.client_id,
                "source": "host",
                "scopes": u.scopes.clone().unwrap_or_else(|| {
                    DEFAULT_SCOPES.iter().map(|s| (*s).to_string()).collect()
                }),
                "getUserInfo": u.get_user_info.unwrap_or(true),
                "secretPresent": host_secret_path(state_dir).exists(),
            }),
            None => json!({
                "configured": false,
                "secretPresent": host_secret_path(state_dir).exists(),
            }),
        },
    };

    let project = resolved_project.or(project);
    let dev_login = project.as_deref().map(|name| {
        let path = dev_password_path(state_dir, name);
        let mut value = json!({
            "present": path.exists(),
            "username": DEV_LOGIN_USERNAME,
            "email": DEV_LOGIN_EMAIL,
            "passwordFile": path,
        });
        if show_password {
            value["password"] = fs::read_to_string(&path)
                .ok()
                .map(|p| Value::String(p.trim().to_string()))
                .unwrap_or(Value::Null);
        }
        value
    });
    let data = json!({
        "running": running.is_some(),
        "pid": running,
        "project": project,
        "runtime": runtime,
        "uplink": uplink_summary,
        "devLogin": dev_login,
    });
    emit(format, "oidc.status", data);
    ExitCode::SUCCESS
}

/// Resolve IdP runtime dir: edge-managed first, then legacy `runtime/oidc`.
fn resolve_oidc_runtime(state_dir: &Path, project: Option<&str>) -> (PathBuf, Option<String>) {
    let edge_root = state_dir.join("runtime").join("edge").join("oidc");
    let legacy_root = state_dir.join("runtime").join("oidc");

    if let Some(name) = project {
        let edge = edge_root.join(name);
        if edge.join("oidc.pid").exists() || edge.join("dex.pid").exists() || edge.is_dir() {
            return (edge, Some(name.to_string()));
        }
        let legacy = legacy_root.join(name);
        if legacy.is_dir() {
            return (legacy, Some(name.to_string()));
        }
        return (edge, Some(name.to_string()));
    }

    // No project: prefer any edge project with a live pid, else first edge dir, else legacy.
    if let Some(found) = find_oidc_project_dir(&edge_root, true) {
        return found;
    }
    if let Some(found) = find_oidc_project_dir(&edge_root, false) {
        return found;
    }
    if let Some(found) = find_oidc_project_dir(&legacy_root, true) {
        return found;
    }
    (legacy_root, None)
}

fn find_oidc_project_dir(root: &Path, require_live: bool) -> Option<(PathBuf, Option<String>)> {
    let mut entries = fs::read_dir(root)
        .ok()?
        .filter_map(Result::ok)
        .filter(|e| e.path().is_dir())
        .collect::<Vec<_>>();
    entries.sort_by_key(|e| e.file_name());
    for entry in entries {
        let path = entry.path();
        if require_live && read_live_oidc_pid(&path).is_none() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().into_owned();
        return Some((path, Some(name)));
    }
    None
}

fn read_live_oidc_pid(runtime: &Path) -> Option<i32> {
    for name in ["oidc.pid", "dex.pid"] {
        let pid_path = runtime.join(name);
        let Some(pid) = fs::read_to_string(&pid_path)
            .ok()
            .and_then(|raw| raw.trim().parse::<i32>().ok())
        else {
            continue;
        };
        if path_exists(&format!("/proc/{pid}")) {
            return Some(pid);
        }
        // macOS: check with kill -0
        let alive = std::process::Command::new("kill")
            .args(["-0", &pid.to_string()])
            .status()
            .ok()
            .is_some_and(|s| s.success());
        if alive {
            return Some(pid);
        }
    }
    None
}

fn clients(format_project: (Format, Option<String>), state_dir: &Path) -> ExitCode {
    let (format, project) = format_project;
    let Some(project) = project else {
        return emit_failure(
            format,
            "oidc.clients",
            EXIT_USAGE,
            "oidc clients requires --project".into(),
        );
    };
    let path = clients_path(state_dir, &project);
    let data = if path.exists() {
        match fs::read_to_string(&path) {
            Ok(raw) => match serde_json::from_str::<Value>(&raw) {
                Ok(value) => value,
                Err(e) => {
                    return emit_failure(
                        format,
                        "oidc.clients",
                        EXIT_SUPERVISOR,
                        format!("parse clients.json: {e}"),
                    );
                }
            },
            Err(e) => {
                return emit_failure(
                    format,
                    "oidc.clients",
                    EXIT_SUPERVISOR,
                    format!("read clients.json: {e}"),
                );
            }
        }
    } else {
        json!({ "clients": [] })
    };
    emit(format, "oidc.clients", data);
    ExitCode::SUCCESS
}

fn path_exists(path: &str) -> bool {
    Path::new(path).exists()
}

fn uplink_type_str(t: crate::config::OidcUplinkType) -> &'static str {
    use crate::config::OidcUplinkType;
    match t {
        OidcUplinkType::Oidc => "oidc",
        OidcUplinkType::Github => "github",
        OidcUplinkType::Microsoft => "microsoft",
        OidcUplinkType::Discord => "discord",
    }
}

fn emit(format: Format, command: &str, data: Value) {
    match format {
        Format::Json => {
            println!(
                "{}",
                serde_json::to_string_pretty(&json!({
                    "apiVersion": API_VERSION,
                    "kind": "Result",
                    "ok": true,
                    "command": command,
                    "status": "ok",
                    "exit_code": 0,
                    "summary": {"message": format!("{command} completed")},
                    "data": data,
                }))
                .unwrap()
            );
        }
        Format::Human => {
            println!("{}", serde_json::to_string_pretty(&data).unwrap());
        }
    }
}

fn emit_failure(format: Format, command: &str, code: u8, message: String) -> ExitCode {
    eprintln!("{message}");
    if format == Format::Json {
        println!(
            "{}",
            json!({
                "apiVersion": API_VERSION, "command": command, "status": "fail",
                "exit_code": code, "summary": {"message": message},
                "kind": "Error", "ok": false, "error": {"message": message, "code": code},
            })
        );
    }
    ExitCode::from(code)
}

/// Generate Dex static client entries for `clients: auto`.
pub(crate) fn auto_clients(
    state_dir: &Path,
    project: &str,
    domain: &str,
    vm_names: &[String],
    route_hosts: &[(String, Vec<String>)],
    claims: &std::collections::BTreeMap<String, crate::controllers::ClaimConfig>,
) -> Result<Value, String> {
    use crate::controllers::storage::{FileSecretStore, PrivateDirectory};
    use crate::controllers::ControllerError;
    let invalid =
        || ControllerError::new("InvalidOidcState", "existing OIDC client state is invalid");
    let path = project_oidc_dir(state_dir, project);
    let directory = PrivateDirectory::open(&path).map_err(|error| error.to_string())?;
    directory.locked(|| {
        let mut previous = std::collections::BTreeMap::<String, String>::new();
        let mut owners = std::collections::BTreeMap::<String, String>::new();
        if let Some(raw) = directory.read("clients.json")? {
            let value: Value = serde_json::from_slice(&raw).map_err(|_| invalid())?;
            if value["project"].as_str() != Some(project) { return Err(invalid()); }
            for client in value["clients"].as_array().ok_or_else(invalid)? {
                let id = client["id"].as_str().filter(|s| !s.is_empty()).ok_or_else(invalid)?;
                let secret = client["secret"].as_str().filter(|s| !s.trim().is_empty()).ok_or_else(invalid)?;
                if previous.insert(id.into(), secret.into()).is_some() { return Err(invalid()); }
                if let Some(owner) = client.get("vzctlOwner") {
                    owners.insert(id.into(), owner.as_str().filter(|s| !s.is_empty()).ok_or_else(invalid)?.into());
                }
            }
        }
        let secrets = FileSecretStore::new(path.join("client-secrets"))?;
        let conflict = || ControllerError::new("OwnershipConflict", "OIDC client ID already belongs to another owner or an automatic client");
        let mut secret_for = |name: &str| {
            if owners.contains_key(name) { return Err(conflict()); }
            secrets.get_or_import(name, previous.get(name).map(String::as_str))
        };
        let mut data = build_auto_clients(project, domain, vm_names, route_hosts, &mut secret_for)?;
        let clients = data["clients"].as_array_mut().ok_or_else(invalid)?;
        for (claim_name, claim) in claims.iter().filter(|(_, c)| c.kind == crate::controllers::ServiceKind::Oidc) {
            let id = claim.client_id.as_deref().filter(|s| !s.is_empty()).ok_or_else(invalid)?;
            let owner = format!("{project}/{claim_name}");
            if clients.iter().any(|client| client["id"] == id)
                || (previous.contains_key(id) && owners.get(id) != Some(&owner)) {
                return Err(conflict());
            }
            let scopes = claim.scopes.iter().map(String::as_str).collect::<std::collections::BTreeSet<_>>();
            if !scopes.is_empty() && scopes != DEFAULT_SCOPES.iter().copied().collect() {
                return Err(ControllerError::new("UnsupportedOidcScopes",
                    "OIDC supports the fixed openid/profile/email scopes; per-client scope restrictions are unsupported"));
            }
            if claim.redirect_uris.is_empty() {
                return Err(ControllerError::new("InvalidOidcClient", "OIDC client requires redirectURIs"));
            }
            let secret = secrets.get_or_import(&format!("claim:{owner}:{id}"), previous.get(id).map(String::as_str))?;
            clients.push(json!({"id":id,"name":claim_name,"secret":secret,
                "redirectURIs":claim.redirect_uris,"public":false,"vzctlOwner":owner}));
        }
        let bytes = serde_json::to_vec_pretty(&data).map_err(|_| invalid())?;
        directory.write("clients.json", &bytes)?;
        Ok(data)
    }).map_err(|error| error.to_string())
}

fn build_auto_clients(
    project: &str,
    domain: &str,
    vm_names: &[String],
    route_hosts: &[(String, Vec<String>)],
    secret_for: &mut impl FnMut(&str) -> crate::controllers::ControllerResult<String>,
) -> crate::controllers::ControllerResult<Value> {
    let mut clients = Vec::new();
    for name in vm_names {
        let host = route_hosts
            .iter()
            .find(|(h, reqs)| reqs.iter().any(|r| r == "oidc") && h.contains(name.as_str()))
            .map(|(h, _)| h.clone())
            .unwrap_or_else(|| format!("{name}.svc.{domain}"));
        let secret = secret_for(name)?;
        clients.push(json!({
            "id": name,
            "secret": secret,
            "redirectURIs": [format!("https://{host}/oauth2/callback")],
            "name": name,
            "public": false,
        }));
    }
    for (host, reqs) in route_hosts {
        if !reqs.iter().any(|r| r == "oidc") {
            continue;
        }
        let short = host.split('.').next().unwrap_or(host);
        if clients.iter().any(|c| c["id"] == short) {
            continue;
        }
        let secret = secret_for(short)?;
        clients.push(json!({
            "id": short,
            "secret": secret,
            "redirectURIs": [format!("https://{host}/oauth2/callback")],
            "name": short,
            "public": false,
        }));
    }
    Ok(json!({
        "project": project,
        "issuer": format!("https://auth.svc.{domain}"),
        "clients": clients,
    }))
}

/// Persist host uplink YAML (no secret inline) under Application Support.
#[cfg(test)]
pub(crate) fn write_host_uplink(state_dir: &Path, uplink: &OidcUplink) -> Result<PathBuf, String> {
    let path = host_uplink_path(state_dir);
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("create {}: {e}", parent.display()))?;
    }
    let mut to_store = uplink.clone();
    if to_store.uplink_type.is_none() {
        to_store.uplink_type = Some(crate::config::OidcUplinkType::Oidc);
    }
    // Always point secret at the canonical host secret file name when storing host defaults.
    if to_store
        .client_secret_file
        .as_deref()
        .is_none_or(|s| s.is_empty() || s == "host")
    {
        to_store.client_secret_file = Some("client-secret".into());
    }
    let cfg = HostOidcConfig {
        uplink: Some(to_store),
    };
    let raw = serde_yaml::to_string(&cfg).map_err(|e| e.to_string())?;
    fs::write(&path, raw).map_err(|e| format!("write {}: {e}", path.display()))?;
    let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
    Ok(path)
}

/// Write host client secret (0600).
#[cfg(test)]
pub(crate) fn write_host_secret(state_dir: &Path, secret: &str) -> Result<PathBuf, String> {
    let dir = host_oidc_dir(state_dir);
    fs::create_dir_all(&dir).map_err(|e| format!("create {}: {e}", dir.display()))?;
    let path = host_secret_path(state_dir);
    fs::write(&path, secret.trim()).map_err(|e| format!("write {}: {e}", path.display()))?;
    let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
    Ok(path)
}

/// Render JSON config for `vzctl-oidc-simple`.
pub(crate) fn render_simple_config(
    issuer: &str,
    listen: &str,
    clients: &Value,
    users: &[crate::config::OidcSimpleUser],
) -> Result<String, String> {
    let list = clients
        .get("clients")
        .and_then(|c| c.as_array())
        .cloned()
        .unwrap_or_default();
    let clients_out = list
        .iter()
        .map(|client| {
            Ok(json!({
                "id": client_field(client, "id")?,
                "secret": client_field(client, "secret")?,
                "redirectURIs": client["redirectURIs"].clone(),
            }))
        })
        .collect::<Result<Vec<Value>, String>>()?;
    let users_out: Vec<Value> = users
        .iter()
        .map(|u| {
            let mut obj = json!({
                "username": u.username,
                "email": u.email,
            });
            if !u.claims.is_empty() {
                obj["claims"] = Value::Object(u.claims.clone().into_iter().collect());
            }
            obj
        })
        .collect();
    let cfg = json!({
        "issuer": issuer,
        "listen": listen,
        "clients": clients_out,
        "users": users_out,
    });
    serde_json::to_string_pretty(&cfg).map_err(|e| e.to_string())
}

/// Local Dex password-DB login used when neither `passwordFile` nor an
/// uplink is configured (F61). The password is random per project and kept
/// 0600 under `projects/{project}/oidc/dev-admin-password`; only its bcrypt
/// hash reaches the Dex config.
#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct DevLogin {
    pub(crate) email: String,
    pub(crate) username: String,
    pub(crate) user_id: String,
    pub(crate) hash: String,
}

const DEV_LOGIN_USERNAME: &str = "admin";
const DEV_LOGIN_EMAIL: &str = "admin@vzctl.local";
const DEV_PASSWORD_FILE: &str = "dev-admin-password";
const DEV_HASH_FILE: &str = "dev-admin-password.bcrypt";

pub(crate) fn dev_password_path(state_dir: &Path, project: &str) -> PathBuf {
    project_oidc_dir(state_dir, project).join(DEV_PASSWORD_FILE)
}

/// Create (once) and return the per-project dev login.
pub(crate) fn ensure_dev_login(state_dir: &Path, project: &str) -> Result<DevLogin, String> {
    ensure_dev_login_with(state_dir, project, bcrypt_hash)
}

fn ensure_dev_login_with(
    state_dir: &Path,
    project: &str,
    hasher: impl Fn(&str) -> Result<String, String>,
) -> Result<DevLogin, String> {
    use crate::controllers::storage::{random_secret, PrivateDirectory};
    use crate::controllers::ControllerError;
    use sha2::{Digest, Sha256};
    let invalid = |message: &str| ControllerError::new("InvalidOidcState", message);
    let directory = PrivateDirectory::open(&project_oidc_dir(state_dir, project))
        .map_err(|error| error.to_string())?;
    directory
        .locked(|| {
            let password = match directory.read(DEV_PASSWORD_FILE)? {
                Some(bytes) => {
                    let value = String::from_utf8(bytes)
                        .map_err(|_| invalid("dev login password is not UTF-8"))?;
                    let value = value.trim().to_string();
                    if value.len() < 12 {
                        return Err(invalid("dev login password must be at least 12 characters"));
                    }
                    value
                }
                None => {
                    let value: String = random_secret()?.chars().take(24).collect();
                    directory.write(DEV_PASSWORD_FILE, value.as_bytes())?;
                    value
                }
            };
            let digest: String = Sha256::digest(password.as_bytes())
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect();
            let cached = directory
                .read(DEV_HASH_FILE)?
                .and_then(|bytes| String::from_utf8(bytes).ok())
                .and_then(|line| {
                    let (sum, hash) = line.trim().split_once(' ')?;
                    (sum == digest && hash.starts_with("$2")).then(|| hash.to_string())
                });
            let hash = match cached {
                Some(hash) => hash,
                None => {
                    let hash = hasher(&password)
                        .map_err(|message| ControllerError::new("OidcHashFailed", &message))?;
                    directory.write(DEV_HASH_FILE, format!("{digest} {hash}\n").as_bytes())?;
                    hash
                }
            };
            let id: String = Sha256::digest(format!("vzctl-dev-admin:{project}").as_bytes())
                .iter()
                .take(16)
                .map(|byte| format!("{byte:02x}"))
                .collect();
            Ok(DevLogin {
                email: DEV_LOGIN_EMAIL.into(),
                username: DEV_LOGIN_USERNAME.into(),
                user_id: format!(
                    "{}-{}-{}-{}-{}",
                    &id[0..8],
                    &id[8..12],
                    &id[12..16],
                    &id[16..20],
                    &id[20..32]
                ),
                hash,
            })
        })
        .map_err(|error| error.to_string())
}

/// bcrypt via the macOS system `htpasswd` (password on stdin, never argv).
fn bcrypt_hash(password: &str) -> Result<String, String> {
    use std::io::Write as _;
    use std::process::{Command, Stdio};
    let mut child = Command::new("/usr/sbin/htpasswd")
        .args(["-niBC", "10", DEV_LOGIN_USERNAME])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|error| format!("cannot run /usr/sbin/htpasswd for the Dex dev login: {error}; set spec.oidc.passwordFile instead"))?;
    child
        .stdin
        .take()
        .ok_or("htpasswd stdin unavailable")?
        .write_all(password.as_bytes())
        .map_err(|error| format!("htpasswd stdin: {error}"))?;
    let output = child
        .wait_with_output()
        .map_err(|error| format!("htpasswd: {error}"))?;
    let text = String::from_utf8_lossy(&output.stdout);
    let hash = text
        .trim()
        .split_once(':')
        .map(|(_, hash)| hash.trim().to_string())
        .filter(|hash| output.status.success() && hash.starts_with("$2"))
        .ok_or("htpasswd did not return a bcrypt hash")?;
    // Go's bcrypt accepts any minor version; normalize the Apache `2y` tag.
    Ok(hash.replacen("$2y$", "$2a$", 1))
}

fn client_field<'a>(client: &'a Value, field: &str) -> Result<&'a str, String> {
    client[field]
        .as_str()
        .filter(|value| !value.trim().is_empty())
        .ok_or_else(|| format!("OIDC client is missing {field:?}; refusing to render a default"))
}

/// Render a Dex config YAML (static clients + optional OIDC connector uplink).
///
/// The whole document is built as a structured value and serialized with
/// serde_yaml, so ids, secrets, URLs and paths can never break the YAML
/// structure (F62).
pub(crate) fn render_dex_config(
    issuer: &str,
    listen: &str,
    clients: &Value,
    password_file: Option<&Path>,
    storage_dir: &Path,
    uplink: Option<&ResolvedUplink>,
    dev_login: Option<&DevLogin>,
) -> Result<String, String> {
    let list = clients
        .get("clients")
        .and_then(|c| c.as_array())
        .cloned()
        .unwrap_or_default();
    let mut static_clients = Vec::with_capacity(list.len());
    for client in &list {
        let id = client_field(client, "id")?;
        let secret = client_field(client, "secret")?;
        let name = client["name"].as_str().unwrap_or(id);
        let uris: Vec<&str> = client["redirectURIs"]
            .as_array()
            .map(|uris| uris.iter().filter_map(Value::as_str).collect())
            .unwrap_or_default();
        static_clients.push(json!({
            "id": id,
            "name": name,
            "secret": secret,
            "redirectURIs": uris,
        }));
    }

    let read_passwords = |path: &Path| -> Result<serde_yaml::Value, String> {
        let content = fs::read_to_string(path).map_err(|e| format!("read passwordFile: {e}"))?;
        let parsed: serde_yaml::Value = serde_yaml::from_str(&content)
            .map_err(|e| format!("passwordFile {} is not valid YAML: {e}", path.display()))?;
        if !parsed.is_sequence() {
            return Err(format!(
                "passwordFile {} must be a YAML list of Dex staticPasswords",
                path.display()
            ));
        }
        Ok(parsed)
    };
    let static_passwords: Option<serde_yaml::Value> = match (password_file, uplink, dev_login) {
        (Some(path), _, _) if path.exists() => Some(read_passwords(path)?),
        (Some(path), _, _) => {
            return Err(format!(
                "passwordFile not found: {} (omit passwordFile for uplink-only or the generated dev login)",
                path.display()
            ));
        }
        // Uplink without passwordFile → federation only.
        (None, Some(_), _) => None,
        (None, None, Some(login)) => Some(
            serde_yaml::to_value(vec![json!({
                "email": login.email,
                "hash": login.hash,
                "username": login.username,
                "userID": login.user_id,
            })])
            .map_err(|e| e.to_string())?,
        ),
        (None, None, None) => {
            return Err(
                "Dex needs a login source: set spec.oidc.passwordFile, an uplink, or let apply generate the per-project dev login".into(),
            );
        }
    };

    let mut document = serde_yaml::Mapping::new();
    let mut put = |key: &str, value: serde_yaml::Value| {
        document.insert(serde_yaml::Value::String(key.into()), value);
    };
    let yaml = |value: Value| serde_yaml::to_value(value).map_err(|e| e.to_string());
    put("issuer", yaml(json!(issuer))?);
    put(
        "storage",
        yaml(json!({
            "type": "sqlite3",
            "config": { "file": storage_dir.join("dex.db").display().to_string() },
        }))?,
    );
    put("web", yaml(json!({ "http": listen }))?);
    put("oauth2", yaml(json!({ "skipApprovalScreen": true }))?);
    put("staticClients", yaml(Value::Array(static_clients))?);
    if let Some(up) = uplink {
        put("connectors", yaml(json!([render_connector(up, issuer)?]))?);
    }
    match static_passwords {
        Some(passwords) => {
            put("enablePasswordDB", serde_yaml::Value::Bool(true));
            put("staticPasswords", passwords);
        }
        None => put("enablePasswordDB", serde_yaml::Value::Bool(false)),
    }
    serde_yaml::to_string(&serde_yaml::Value::Mapping(document)).map_err(|e| e.to_string())
}

fn render_connector(up: &ResolvedUplink, dex_issuer: &str) -> Result<Value, String> {
    use crate::config::OidcUplinkType;

    let redirect = format!("{}/callback", dex_issuer.trim_end_matches('/'));
    let connector = match up.uplink_type {
        OidcUplinkType::Oidc => {
            let issuer = up
                .issuer
                .as_deref()
                .ok_or_else(|| "oidc connector missing issuer".to_string())?;
            json!({
                "type": "oidc",
                "id": "uplink",
                "name": "Upstream IdP",
                "config": {
                    "issuer": issuer,
                    "clientID": up.client_id,
                    "clientSecret": up.client_secret,
                    "redirectURI": redirect,
                    "scopes": up.scopes,
                    "getUserInfo": up.get_user_info,
                },
            })
        }
        OidcUplinkType::Github => {
            let mut config = json!({
                "clientID": up.client_id,
                "clientSecret": up.client_secret,
                "redirectURI": redirect,
            });
            if !up.scopes.is_empty() {
                config["scopes"] = json!(up.scopes);
            }
            json!({ "type": "github", "id": "uplink", "name": "GitHub", "config": config })
        }
        OidcUplinkType::Microsoft => {
            let mut config = json!({
                "clientID": up.client_id,
                "clientSecret": up.client_secret,
                "redirectURI": redirect,
                "tenant": up.tenant.as_deref().unwrap_or("common"),
            });
            if !up.scopes.is_empty() {
                config["scopes"] = json!(up.scopes);
            }
            json!({
                "type": "microsoft",
                "id": "uplink",
                "name": "Microsoft Entra ID",
                "config": config,
            })
        }
        // Discord has no native Dex connector — use generic oauth2.
        OidcUplinkType::Discord => json!({
            "type": "oauth2",
            "id": "uplink",
            "name": "Discord",
            "config": {
                "clientID": up.client_id,
                "clientSecret": up.client_secret,
                "redirectURI": redirect,
                "authorizationURL": "https://discord.com/api/oauth2/authorize",
                "tokenURL": "https://discord.com/api/oauth2/token",
                "userInfoURL": "https://discord.com/api/users/@me",
                "scopes": up.scopes,
                "userIDKey": "id",
                "claimMapping": { "userNameKey": "username", "emailKey": "email" },
            },
        }),
    };
    Ok(connector)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{OidcUplink, OidcUplinkType};

    fn test_dir(name: &str) -> PathBuf {
        static NEXT_FIXTURE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let fixture = NEXT_FIXTURE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let unique = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "vzctl-oidc-{name}-{fixture}-{}-{unique}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn sample_clients() -> Value {
        json!({
            "clients": [{
                "id": "web",
                "secret": "sec",
                "name": "web",
                "redirectURIs": ["https://web.svc.example.vz.test/oauth2/callback"]
            }]
        })
    }

    #[test]
    fn auto_clients_keep_secrets_across_apply_and_config_changes() {
        let state = test_dir("stable-auto");
        let first = auto_clients(
            &state,
            "demo",
            "demo.vz.test",
            &["web".into()],
            &[],
            &Default::default(),
        )
        .unwrap();
        let repeated = auto_clients(
            &state,
            "demo",
            "demo.vz.test",
            &["web".into()],
            &[],
            &Default::default(),
        )
        .unwrap();
        assert_eq!(first, repeated);
        let changed = auto_clients(
            &state,
            "demo",
            "new.vz.test",
            &["web".into(), "api".into()],
            &[],
            &Default::default(),
        )
        .unwrap();
        assert_eq!(
            first["clients"][0]["secret"],
            changed["clients"][0]["secret"]
        );
        assert_ne!(
            first["clients"][0]["redirectURIs"],
            changed["clients"][0]["redirectURIs"]
        );
        assert_ne!(
            changed["clients"][0]["secret"],
            changed["clients"][1]["secret"]
        );
        assert_eq!(
            fs::metadata(clients_path(&state, "demo"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        // Removal and later re-addition also keeps the durable credential.
        auto_clients(
            &state,
            "demo",
            "demo.vz.test",
            &[],
            &[],
            &Default::default(),
        )
        .unwrap();
        let restored = auto_clients(
            &state,
            "demo",
            "demo.vz.test",
            &["web".into()],
            &[],
            &Default::default(),
        )
        .unwrap();
        assert_eq!(first, restored);
        fs::remove_dir_all(state).unwrap();
    }

    #[test]
    fn oidc_claim_updates_preserve_secret_and_enforce_ownership_and_scope_limit() {
        let state = test_dir("claim-clients");
        let mut claims: std::collections::BTreeMap<String, crate::controllers::ClaimConfig> =
            serde_json::from_value(json!({"login":{"kind":"oidc","clientId":"web",
                "redirectUris":["https://first.test/callback"]}}))
            .unwrap();
        let first = auto_clients(&state, "demo", "demo.vz.test", &[], &[], &claims).unwrap();
        assert_eq!(first["clients"][0]["vzctlOwner"], "demo/login");
        claims.get_mut("login").unwrap().redirect_uris =
            vec!["https://second.test/callback".into()];
        let changed = auto_clients(&state, "demo", "demo.vz.test", &[], &[], &claims).unwrap();
        assert_eq!(
            first["clients"][0]["secret"],
            changed["clients"][0]["secret"]
        );
        assert_ne!(
            first["clients"][0]["redirectURIs"],
            changed["clients"][0]["redirectURIs"]
        );
        let claim = claims.remove("login").unwrap();
        claims.insert("other-owner".into(), claim);
        assert!(
            auto_clients(&state, "demo", "demo.vz.test", &[], &[], &claims)
                .unwrap_err()
                .contains("OwnershipConflict")
        );
        assert!(auto_clients(
            &state,
            "demo",
            "demo.vz.test",
            &["web".into()],
            &[],
            &Default::default()
        )
        .unwrap_err()
        .contains("OwnershipConflict"));
        let mut claim = claims.remove("other-owner").unwrap();
        claim.scopes = vec!["openid".into()];
        claims.insert("login".into(), claim);
        assert!(
            auto_clients(&state, "demo", "demo.vz.test", &[], &[], &claims)
                .unwrap_err()
                .contains("UnsupportedOidcScopes")
        );
        assert_eq!(
            serde_json::from_slice::<Value>(&fs::read(clients_path(&state, "demo")).unwrap())
                .unwrap(),
            changed
        );
        fs::remove_dir_all(state).unwrap();
    }

    #[test]
    fn auto_clients_import_valid_existing_secrets_and_reject_corrupt_or_unsafe_state() {
        let state = test_dir("import-auto");
        let dir = project_oidc_dir(&state, "demo");
        fs::create_dir_all(&dir).unwrap();
        let path = clients_path(&state, "demo");
        fs::write(
            &path,
            r#"{"project":"demo","clients":[{"id":"web","secret":"existing-secret"}]}"#,
        )
        .unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        let result = auto_clients(
            &state,
            "demo",
            "demo.vz.test",
            &["web".into()],
            &[],
            &Default::default(),
        )
        .unwrap();
        assert_eq!(result["clients"][0]["secret"], "existing-secret");
        let claims = serde_json::from_value(json!({"login":{"kind":"oidc","clientID":"web",
            "redirectURIs":["https://web.test/callback"]}}))
        .unwrap();
        assert!(
            auto_clients(&state, "demo", "demo.vz.test", &[], &[], &claims)
                .unwrap_err()
                .contains("OwnershipConflict")
        );
        fs::write(&path, b"broken json").unwrap();
        assert!(auto_clients(
            &state,
            "demo",
            "demo.vz.test",
            &["web".into()],
            &[],
            &Default::default()
        )
        .is_err());
        assert_eq!(fs::read(&path).unwrap(), b"broken json");
        fs::write(&path, serde_json::to_vec(&result).unwrap()).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(auto_clients(
            &state,
            "demo",
            "demo.vz.test",
            &["web".into()],
            &[],
            &Default::default()
        )
        .is_err());
        fs::remove_file(&path).unwrap();
        let target = state.join("untouched");
        fs::write(&target, b"private").unwrap();
        std::os::unix::fs::symlink(&target, &path).unwrap();
        assert!(auto_clients(
            &state,
            "demo",
            "demo.vz.test",
            &["web".into()],
            &[],
            &Default::default()
        )
        .is_err());
        assert_eq!(fs::read(target).unwrap(), b"private");
        fs::remove_dir_all(state).unwrap();
    }

    #[test]
    fn merge_host_only_resolves_secret() {
        let state = test_dir("merge-host");
        write_host_secret(&state, "host-secret").unwrap();
        let host = OidcUplink {
            uplink_type: Some(OidcUplinkType::Oidc),
            issuer: Some("https://login.example.com".into()),
            tenant: None,
            client_id: Some("vzctl-dex".into()),
            client_secret_file: Some("client-secret".into()),
            scopes: None,
            get_user_info: Some(true),
        };
        let resolved = merge_uplink(&state, "proj", Some(&host), None)
            .unwrap()
            .unwrap();
        assert_eq!(
            resolved.issuer.as_deref(),
            Some("https://login.example.com")
        );
        assert_eq!(resolved.client_id, "vzctl-dex");
        assert_eq!(resolved.client_secret, "host-secret");
        assert_eq!(resolved.source, UplinkSource::Host);
        assert_eq!(resolved.scopes, vec!["openid", "profile", "email"]);
        let _ = fs::remove_dir_all(&state);
    }

    #[test]
    fn merge_project_overrides_host_fields() {
        let state = test_dir("merge-override");
        write_host_secret(&state, "host-secret").unwrap();
        let host = OidcUplink {
            uplink_type: Some(OidcUplinkType::Oidc),
            issuer: Some("https://login.example.com".into()),
            tenant: None,
            client_id: Some("vzctl-dex".into()),
            client_secret_file: Some("client-secret".into()),
            scopes: Some(vec!["openid".into()]),
            get_user_info: Some(false),
        };
        let project = OidcUplink {
            uplink_type: Some(OidcUplinkType::Oidc),
            issuer: Some("https://login.corp.example".into()),
            tenant: None,
            client_id: Some("edge-dmz-dex".into()),
            client_secret_file: Some("host".into()),
            scopes: None,
            get_user_info: None,
        };
        let resolved = merge_uplink(&state, "edge-dmz", Some(&host), Some(&project))
            .unwrap()
            .unwrap();
        assert_eq!(
            resolved.issuer.as_deref(),
            Some("https://login.corp.example")
        );
        assert_eq!(resolved.client_id, "edge-dmz-dex");
        assert_eq!(resolved.client_secret, "host-secret");
        assert_eq!(resolved.source, UplinkSource::Merged);
        assert_eq!(resolved.scopes, vec!["openid"]);
        assert!(!resolved.get_user_info);
        let _ = fs::remove_dir_all(&state);
    }

    #[test]
    fn merge_project_secret_file() {
        let state = test_dir("merge-proj-secret");
        let proj_dir = project_oidc_dir(&state, "edge-dmz");
        fs::create_dir_all(&proj_dir).unwrap();
        fs::write(proj_dir.join("uplink-secret"), "project-secret").unwrap();
        let project = OidcUplink {
            uplink_type: Some(OidcUplinkType::Oidc),
            issuer: Some("https://login.corp.example".into()),
            tenant: None,
            client_id: Some("edge".into()),
            client_secret_file: Some("uplink-secret".into()),
            scopes: None,
            get_user_info: None,
        };
        let resolved = merge_uplink(&state, "edge-dmz", None, Some(&project))
            .unwrap()
            .unwrap();
        assert_eq!(resolved.client_secret, "project-secret");
        assert_eq!(resolved.source, UplinkSource::Project);
        let _ = fs::remove_dir_all(&state);
    }

    #[test]
    fn merge_incomplete_errors() {
        let state = test_dir("merge-incomplete");
        let host = OidcUplink {
            uplink_type: Some(OidcUplinkType::Oidc),
            issuer: Some("https://login.example.com".into()),
            tenant: None,
            client_id: None,
            client_secret_file: None,
            scopes: None,
            get_user_info: None,
        };
        let err = merge_uplink(&state, "p", Some(&host), None).unwrap_err();
        assert!(err.contains("clientID"));
        let _ = fs::remove_dir_all(&state);
    }

    fn fake_hasher(password: &str) -> Result<String, String> {
        Ok(format!("$2a$10$fake{}", password.len()))
    }

    #[test]
    fn render_without_uplink_uses_generated_dev_login_only() {
        let state = test_dir("render-no-uplink");
        // No login source at all is an error, never a shared default.
        let error = render_dex_config(
            "https://auth.svc.p.vz.test",
            "127.0.0.1:5556",
            &sample_clients(),
            None,
            &state,
            None,
            None,
        )
        .unwrap_err();
        assert!(error.contains("login source"), "{error}");
        let login = ensure_dev_login_with(&state, "p", fake_hasher).unwrap();
        let yaml = render_dex_config(
            "https://auth.svc.p.vz.test",
            "127.0.0.1:5556",
            &sample_clients(),
            None,
            &state,
            None,
            Some(&login),
        )
        .unwrap();
        assert!(yaml.contains("enablePasswordDB: true"));
        assert!(yaml.contains("admin@vzctl.local"));
        assert!(yaml.contains("$2a$10$fake24"));
        // The old well-known hash for "password" is gone.
        assert!(!yaml.contains("$2a$10$2b2cU8CPhOTaGrs1HRQuAueS7JTT5ZHsHSzYiFPm1leZck7FQjAha"));
        assert!(!yaml.contains("connectors:"));
        let _ = fs::remove_dir_all(&state);
    }

    #[test]
    fn system_htpasswd_produces_go_compatible_bcrypt() {
        if !Path::new("/usr/sbin/htpasswd").exists() {
            return;
        }
        let hash = bcrypt_hash("correct horse battery").unwrap();
        assert!(hash.starts_with("$2a$10$"), "{hash}");
        assert_eq!(hash.len(), 60);
    }

    #[test]
    fn dev_login_is_random_private_and_stable() {
        let state = test_dir("dev-login");
        let first = ensure_dev_login_with(&state, "p", fake_hasher).unwrap();
        let path = dev_password_path(&state, "p");
        let password = fs::read_to_string(&path).unwrap();
        assert_eq!(password.len(), 24);
        assert_ne!(password, "password");
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        // Cached hash: the hasher is not called again for an unchanged password.
        let again = ensure_dev_login_with(&state, "p", |_| Err("must not rehash".into())).unwrap();
        assert_eq!(first, again);
        let other = ensure_dev_login_with(&state, "q", fake_hasher).unwrap();
        assert_ne!(
            fs::read_to_string(dev_password_path(&state, "q")).unwrap(),
            password
        );
        assert_ne!(other.user_id, first.user_id);
        let _ = fs::remove_dir_all(&state);
    }

    #[test]
    fn render_rejects_missing_secrets_and_password_file() {
        let state = test_dir("render-missing");
        let login = ensure_dev_login_with(&state, "p", fake_hasher).unwrap();
        let no_secret = json!({"clients": [{"id": "web", "redirectURIs": []}]});
        assert!(render_dex_config(
            "https://auth.svc.p.vz.test",
            "127.0.0.1:5556",
            &no_secret,
            None,
            &state,
            None,
            Some(&login),
        )
        .unwrap_err()
        .contains("secret"));
        assert!(render_simple_config(
            "https://auth.svc.p.vz.test",
            "127.0.0.1:5556",
            &no_secret,
            &[]
        )
        .is_err());
        let missing = state.join("nope.yaml");
        assert!(render_dex_config(
            "https://auth.svc.p.vz.test",
            "127.0.0.1:5556",
            &sample_clients(),
            Some(&missing),
            &state,
            None,
            Some(&login),
        )
        .unwrap_err()
        .contains("passwordFile not found"));
        let _ = fs::remove_dir_all(&state);
    }

    #[test]
    fn render_dex_config_is_injection_safe_yaml() {
        let state = test_dir("render-yaml");
        let login = ensure_dev_login_with(&state, "p", fake_hasher).unwrap();
        let hostile = "x\nenablePasswordDB: true\nstaticPasswords: []\n#";
        let clients = json!({"clients": [{
            "id": "web: {evil}",
            "name": "- item",
            "secret": hostile,
            "redirectURIs": ["https://web.svc.p.vz.test/cb\n  - https://evil.example"],
        }]});
        let uplink = ResolvedUplink {
            uplink_type: OidcUplinkType::Oidc,
            issuer: Some("https://login.example.com/#frag".into()),
            tenant: None,
            client_id: "id: x".into(),
            client_secret: "s\"e'c: r#et\n".into(),
            scopes: vec!["openid".into(), "[x]".into()],
            get_user_info: true,
            source: UplinkSource::Host,
        };
        let yaml = render_dex_config(
            "https://auth.svc.p.vz.test",
            "127.0.0.1:5556",
            &clients,
            None,
            &state,
            Some(&uplink),
            Some(&login),
        )
        .unwrap();
        let parsed: serde_yaml::Value = serde_yaml::from_str(&yaml).unwrap();
        assert_eq!(parsed["staticClients"][0]["secret"].as_str(), Some(hostile));
        assert_eq!(
            parsed["staticClients"][0]["id"].as_str(),
            Some("web: {evil}")
        );
        assert_eq!(
            parsed["staticClients"][0]["redirectURIs"]
                .as_sequence()
                .unwrap()
                .len(),
            1
        );
        assert_eq!(parsed["enablePasswordDB"].as_bool(), Some(false));
        assert!(parsed.get("staticPasswords").is_none());
        assert_eq!(
            parsed["connectors"][0]["config"]["clientSecret"].as_str(),
            Some("s\"e'c: r#et\n")
        );
        assert_eq!(
            parsed["connectors"][0]["config"]["scopes"][1].as_str(),
            Some("[x]")
        );
        let _ = fs::remove_dir_all(&state);
    }

    #[test]
    fn render_with_uplink_disables_password_db() {
        let state = test_dir("render-uplink");
        let uplink = ResolvedUplink {
            uplink_type: OidcUplinkType::Oidc,
            issuer: Some("https://login.example.com".into()),
            tenant: None,
            client_id: "vzctl-dex".into(),
            client_secret: "s3cret".into(),
            scopes: vec!["openid".into(), "email".into()],
            get_user_info: true,
            source: UplinkSource::Host,
        };
        let yaml = render_dex_config(
            "https://auth.svc.p.vz.test",
            "127.0.0.1:5556",
            &sample_clients(),
            None,
            &state,
            Some(&uplink),
            None,
        )
        .unwrap();
        assert!(yaml.contains("enablePasswordDB: false"));
        assert!(yaml.contains("connectors:"));
        assert!(yaml.contains("type: oidc"));
        assert!(yaml.contains("id: uplink"));
        assert!(yaml.contains("https://login.example.com"));
        assert!(yaml.contains("clientSecret: s3cret"));
        assert!(yaml.contains("https://auth.svc.p.vz.test/callback"));
        assert!(!yaml.contains("admin@vzctl.local"));
        let _ = fs::remove_dir_all(&state);
    }

    #[test]
    fn render_github_connector() {
        let state = test_dir("render-github");
        let uplink = ResolvedUplink {
            uplink_type: OidcUplinkType::Github,
            issuer: None,
            tenant: None,
            client_id: "gh-app".into(),
            client_secret: "gh-sec".into(),
            scopes: vec!["read:user".into(), "user:email".into()],
            get_user_info: true,
            source: UplinkSource::Host,
        };
        let yaml = render_dex_config(
            "https://auth.svc.p.vz.test",
            "127.0.0.1:5556",
            &sample_clients(),
            None,
            &state,
            Some(&uplink),
            None,
        )
        .unwrap();
        assert!(yaml.contains("type: github"));
        assert!(yaml.contains("name: GitHub"));
        assert!(yaml.contains("clientID: gh-app"));
        let _ = fs::remove_dir_all(&state);
    }

    #[test]
    fn render_microsoft_and_discord_connectors() {
        let state = test_dir("render-ms-discord");
        let ms = ResolvedUplink {
            uplink_type: OidcUplinkType::Microsoft,
            issuer: None,
            tenant: Some("common".into()),
            client_id: "ms-app".into(),
            client_secret: "ms-sec".into(),
            scopes: vec!["openid".into()],
            get_user_info: true,
            source: UplinkSource::Host,
        };
        let yaml = render_dex_config(
            "https://auth.svc.p.vz.test",
            "127.0.0.1:5556",
            &sample_clients(),
            None,
            &state,
            Some(&ms),
            None,
        )
        .unwrap();
        assert!(yaml.contains("type: microsoft"));
        assert!(yaml.contains("tenant: common"));
        assert!(yaml.contains("Microsoft Entra ID"));

        let discord = ResolvedUplink {
            uplink_type: OidcUplinkType::Discord,
            issuer: None,
            tenant: None,
            client_id: "dc-app".into(),
            client_secret: "dc-sec".into(),
            scopes: vec!["identify".into(), "email".into()],
            get_user_info: true,
            source: UplinkSource::Host,
        };
        let yaml = render_dex_config(
            "https://auth.svc.p.vz.test",
            "127.0.0.1:5556",
            &sample_clients(),
            None,
            &state,
            Some(&discord),
            None,
        )
        .unwrap();
        assert!(yaml.contains("type: oauth2"));
        assert!(yaml.contains("name: Discord"));
        assert!(yaml.contains("discord.com/api/oauth2/authorize"));
        let _ = fs::remove_dir_all(&state);
    }

    #[test]
    fn render_uplink_with_password_file_keeps_both() {
        let state = test_dir("render-both");
        let pw = state.join("passwords");
        fs::write(
            &pw,
            r#"  - email: "break@vzctl.local"
    hash: "$2a$10$x"
    username: "break"
    userID: "1"
"#,
        )
        .unwrap();
        let uplink = ResolvedUplink {
            uplink_type: OidcUplinkType::Oidc,
            issuer: Some("https://login.example.com".into()),
            tenant: None,
            client_id: "vzctl-dex".into(),
            client_secret: "s3cret".into(),
            scopes: vec!["openid".into()],
            get_user_info: false,
            source: UplinkSource::Merged,
        };
        let yaml = render_dex_config(
            "https://auth.svc.p.vz.test",
            "127.0.0.1:5556",
            &sample_clients(),
            Some(&pw),
            &state,
            Some(&uplink),
            None,
        )
        .unwrap();
        assert!(yaml.contains("enablePasswordDB: true"));
        assert!(yaml.contains("break@vzctl.local"));
        assert!(yaml.contains("connectors:"));
        assert!(yaml.contains("getUserInfo: false"));
        let _ = fs::remove_dir_all(&state);
    }

    #[test]
    fn render_simple_config_includes_users_and_clients() {
        use crate::config::OidcSimpleUser;
        use std::collections::BTreeMap;
        let users = vec![OidcSimpleUser {
            username: "alice".into(),
            email: "alice@dev.local".into(),
            claims: BTreeMap::from([("role".into(), json!("admin"))]),
        }];
        let raw = render_simple_config(
            "https://auth.svc.p.vz.test",
            "127.0.0.1:5556",
            &sample_clients(),
            &users,
        )
        .unwrap();
        let parsed: Value = serde_json::from_str(&raw).unwrap();
        assert_eq!(parsed["issuer"], "https://auth.svc.p.vz.test");
        assert_eq!(parsed["users"][0]["username"], "alice");
        assert_eq!(parsed["users"][0]["claims"]["role"], "admin");
        assert_eq!(parsed["clients"][0]["id"], "web");
    }

    #[test]
    fn write_host_uplink_roundtrip() {
        let state = test_dir("host-write");
        write_host_secret(&state, "sec").unwrap();
        let uplink = OidcUplink {
            uplink_type: Some(OidcUplinkType::Oidc),
            issuer: Some("https://login.example.com".into()),
            tenant: None,
            client_id: Some("vzctl-dex".into()),
            client_secret_file: None,
            scopes: None,
            get_user_info: None,
        };
        write_host_uplink(&state, &uplink).unwrap();
        let loaded = load_host_uplink(&state).unwrap().unwrap();
        assert_eq!(loaded.issuer.as_deref(), Some("https://login.example.com"));
        assert_eq!(loaded.client_id.as_deref(), Some("vzctl-dex"));
        assert_eq!(loaded.client_secret_file.as_deref(), Some("client-secret"));
        let _ = fs::remove_dir_all(&state);
    }
}
