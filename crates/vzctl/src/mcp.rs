//! `vzctl mcp` — MCP endpoint status and access-token management.
//!
//! The token store lives in `vzctl-mcp-auth`; this module is its only writer
//! (the supervisor REST endpoints and the native app call this command).

use std::process::ExitCode;

use serde_json::{json, Value};
use vzctl_mcp_auth::{
    api::ApiClient, endpoint_url, listen_address, Scope, StackAccess, StoreError, TokenRecord,
    TokenStore, PROTOCOL_VERSION, SERVICE_LABEL,
};

use crate::exit::{EXIT_INVALID_INPUT, EXIT_UNAVAILABLE, EXIT_USAGE};
use crate::failure::Failure;
use crate::CLI_API_VERSION;

#[derive(Debug, PartialEq, Eq)]
enum Action {
    Status,
    List,
    Create {
        name: String,
        scope: Scope,
        stack_id: Option<String>,
        ttl_seconds: Option<u32>,
    },
    Revoke {
        id: String,
    },
}

impl Action {
    fn command(&self) -> &'static str {
        match self {
            Action::Status => "mcp.status",
            Action::List => "mcp.token.list",
            Action::Create { .. } => "mcp.token.create",
            Action::Revoke { .. } => "mcp.token.revoke",
        }
    }
}

/// Entry point for `vzctl mcp ...`.
pub(crate) fn command(args: impl Iterator<Item = String>) -> ExitCode {
    let args: Vec<String> = args.collect();
    let json = crate::json_requested(&args);
    let action = match parse(&args) {
        Ok(action) => action,
        Err(failure) => {
            return crate::emit_command_failure(json, "mcp", failure.code, &failure.message)
        }
    };
    let store = TokenStore::open_default();
    match run(&action, &store) {
        Ok(output) => emit(json, &action, output),
        Err(failure) => {
            crate::emit_command_failure(json, action.command(), failure.code, &failure.message)
        }
    }
}

/// Parses everything after `mcp`; the `--format` pair may stand anywhere.
fn parse(args: &[String]) -> Result<Action, Failure> {
    let words = strip_format(args)?;
    match words.as_slice() {
        ["status"] => Ok(Action::Status),
        ["token", "list"] => Ok(Action::List),
        ["token", "revoke", id] => Ok(Action::Revoke { id: id.to_string() }),
        ["token", "create", rest @ ..] => parse_create(rest),
        _ => Err(Failure::new(
            EXIT_USAGE,
            "usage: vzctl mcp status | token list | token create --name <name> [--scope read|control|admin] [--stack-id <registry-id>] [--ttl-seconds <seconds>] | token revoke <id>",
        )),
    }
}

fn parse_create(args: &[&str]) -> Result<Action, Failure> {
    let mut name = None;
    let mut scope = None;
    let mut stack_id = None;
    let mut ttl_seconds = None;
    let mut iter = args.iter();
    while let Some(flag) = iter.next() {
        let value = iter
            .next()
            .filter(|value| !value.starts_with("--"))
            .ok_or_else(|| Failure::new(EXIT_USAGE, format!("{flag} requires a value")))?;
        match *flag {
            "--name" if name.is_none() => name = Some(value.to_string()),
            "--scope" if scope.is_none() => {
                scope = Some(
                    value
                        .parse()
                        .map_err(|message: String| Failure::new(EXIT_INVALID_INPUT, message))?,
                )
            }
            "--stack-id" if stack_id.is_none() => stack_id = Some(value.to_string()),
            "--ttl-seconds" if ttl_seconds.is_none() => {
                ttl_seconds = Some(value.parse::<u32>().ok().filter(|n| *n > 0).ok_or_else(
                    || {
                        Failure::new(
                            EXIT_INVALID_INPUT,
                            "--ttl-seconds must be a positive whole number (1..4294967295)",
                        )
                    },
                )?);
            }
            other => {
                return Err(Failure::new(
                    EXIT_USAGE,
                    format!("unknown or repeated option: {other}"),
                ))
            }
        }
    }
    let name = name.ok_or_else(|| Failure::new(EXIT_USAGE, "token create requires --name"))?;
    let scope = scope.unwrap_or(Scope::Read);
    if scope != Scope::Read && (stack_id.is_some() || ttl_seconds.is_some()) {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            "--stack-id and --ttl-seconds require scope read",
        ));
    }
    Ok(Action::Create {
        name,
        scope,
        stack_id,
        ttl_seconds,
    })
}

/// Removes `--format human|json`, which `command` evaluates separately.
fn strip_format(args: &[String]) -> Result<Vec<&str>, Failure> {
    let mut words = Vec::new();
    let mut iter = args.iter().map(String::as_str);
    while let Some(arg) = iter.next() {
        if arg != "--format" {
            words.push(arg);
        } else if !matches!(iter.next(), Some("human" | "json")) {
            return Err(Failure::new(EXIT_USAGE, "--format requires human or json"));
        }
    }
    Ok(words)
}

/// Structured result: summary message plus top-level payload fields.
#[derive(Debug)]
struct Output {
    message: String,
    changed: Option<bool>,
    payload: Value,
    human: String,
}

fn run(action: &Action, store: &TokenStore) -> Result<Output, Failure> {
    match action {
        Action::Status => status(store),
        Action::List => {
            let tokens = store.list().map_err(store_failure)?;
            Ok(Output {
                message: format!("{} MCP token(s)", tokens.len()),
                changed: None,
                human: human_list(&tokens),
                payload: json!({ "tokens": tokens.iter().map(token_json).collect::<Vec<_>>() }),
            })
        }
        Action::Create {
            name,
            scope,
            stack_id,
            ttl_seconds,
        } => {
            let target = stack_id
                .as_deref()
                .map(|id| {
                    let api = ApiClient::from_env()
                        .map_err(|message| Failure::new(EXIT_UNAVAILABLE, message))?;
                    Ok::<_, Failure>(
                        StackAccess::resolve(&api, id)
                            .map_err(store_failure)?
                            .target,
                    )
                })
                .transpose()?;
            let issued = store
                .create_with_limits(name, *scope, target, *ttl_seconds)
                .map_err(store_failure)?;
            let mut token = token_json(&issued.record);
            token["secret"] = json!(issued.secret);
            Ok(Output {
                message: format!("created MCP token {} ({})", issued.record.name, scope),
                changed: Some(true),
                human: format!(
                    "created {} ({}, scope {}){}\n\n  {}\n\nThe secret is shown only once. Use it as `Authorization: Bearer <secret>`.",
                    issued.record.name, issued.record.id, scope, human_limits(&issued.record), issued.secret
                ),
                payload: json!({ "token": token }),
            })
        }
        Action::Revoke { id } => {
            let removed = store.revoke(id).map_err(store_failure)?;
            Ok(Output {
                message: format!("revoked MCP token {}", removed.name),
                changed: Some(true),
                human: format!("revoked {} ({})", removed.name, removed.id),
                payload: json!({ "token": { "id": removed.id } }),
            })
        }
    }
}

fn status(store: &TokenStore) -> Result<Output, Failure> {
    let listen = listen_address();
    let url = endpoint_url(&listen);
    let (installed, loaded) = crate::services::mcp_agent_state();
    let token_count = store.list().map_err(store_failure)?.len();
    let state = match (installed, loaded) {
        (_, true) => "running",
        (true, false) => "not loaded (vzctl services start mcp)",
        (false, _) => "not installed (make install)",
    };
    Ok(Output {
        message: format!("MCP {url}: {state}, {token_count} token(s)"),
        changed: None,
        human: format!(
            "endpoint   {url}\nprotocol   {PROTOCOL_VERSION}\nservice    {SERVICE_LABEL}: {state}\ntokens     {token_count}\nstdio      vzctl-mcp (no token)"
        ),
        payload: json!({
            "mcp": {
                "url": url,
                "listen": listen,
                "protocol_version": PROTOCOL_VERSION,
                "service": { "label": SERVICE_LABEL, "installed": installed, "loaded": loaded },
                "token_count": token_count,
            }
        }),
    })
}

fn token_json(record: &TokenRecord) -> Value {
    let mut token = json!({
        "id": record.id,
        "name": record.name,
        "scope": record.scope,
        "created_unix": record.created_unix,
    });
    if let Some(target) = &record.target {
        token["stack_id"] = json!(target.stack_id);
        token["project"] = json!(target.project);
        token["stack_path"] = json!(target.path);
    }
    if let Some(expires) = record.expires_unix {
        token["expires_unix"] = json!(expires);
    }
    token
}

fn human_limits(token: &TokenRecord) -> String {
    let mut limits = String::new();
    if let Some(target) = &token.target {
        limits.push_str(&format!(
            "  stack={:?} project={} path={:?}",
            target.stack_id, target.project, target.path
        ));
    }
    if let Some(expires) = token.expires_unix {
        limits.push_str(&format!("  expires_unix={expires}"));
    }
    limits
}

fn human_list(tokens: &[TokenRecord]) -> String {
    if tokens.is_empty() {
        return "no MCP tokens (vzctl mcp token create --name <name> --scope read|control|admin)"
            .into();
    }
    let mut out = format!("{:<12} {:<8} {:<12} NAME", "ID", "SCOPE", "CREATED");
    for token in tokens {
        out.push_str(&format!(
            "\n{:<12} {:<8} {:<12} {}{}",
            token.id,
            token.scope.as_str(),
            token.created_unix,
            token.name,
            human_limits(token)
        ));
    }
    out
}

fn store_failure(error: StoreError) -> Failure {
    let code = match error {
        StoreError::Invalid(_) | StoreError::NotFound(_) => EXIT_INVALID_INPUT,
        StoreError::Io(_) => EXIT_UNAVAILABLE,
    };
    Failure::new(code, error.to_string())
}

fn emit(json: bool, action: &Action, output: Output) -> ExitCode {
    if !json {
        println!("{}", output.human);
        return ExitCode::SUCCESS;
    }
    let mut envelope = json!({
        "apiVersion": CLI_API_VERSION,
        "command": action.command(),
        "status": "ok",
        "exit_code": 0,
        "summary": { "message": output.message },
    });
    if let Some(changed) = output.changed {
        envelope["summary"]["changed"] = json!(changed);
    }
    if let (Some(target), Value::Object(payload)) = (envelope.as_object_mut(), output.payload) {
        target.extend(payload);
    }
    println!("{envelope}");
    ExitCode::SUCCESS
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(words: &[&str]) -> Vec<String> {
        words.iter().map(|word| word.to_string()).collect()
    }

    #[test]
    fn parses_all_actions_and_ignores_format() {
        assert_eq!(
            parse(&args(&["status", "--format", "json"])).unwrap(),
            Action::Status
        );
        assert_eq!(parse(&args(&["token", "list"])).unwrap(), Action::List);
        assert_eq!(
            parse(&args(&[
                "token", "create", "--name", "my agent", "--scope", "admin"
            ]))
            .unwrap(),
            Action::Create {
                name: "my agent".into(),
                scope: Scope::Admin,
                stack_id: None,
                ttl_seconds: None,
            }
        );
        assert_eq!(
            parse(&args(&["--format", "json", "token", "revoke", "t_1"])).unwrap(),
            Action::Revoke { id: "t_1".into() }
        );
    }

    #[test]
    fn rejects_missing_and_unknown_formats() {
        for words in [&["status", "--format"][..], &["status", "--format", "yaml"]] {
            assert_eq!(parse(&args(words)).unwrap_err().code, EXIT_USAGE);
        }
    }

    #[test]
    fn create_defaults_to_read_and_requires_name() {
        assert_eq!(
            parse(&args(&["token", "create", "--name", "ci"])).unwrap(),
            Action::Create {
                name: "ci".into(),
                scope: Scope::Read,
                stack_id: None,
                ttl_seconds: None,
            }
        );
        assert!(parse(&args(&["token", "create"])).is_err());
        assert_eq!(
            parse(&args(&[
                "token", "create", "--name", "x", "--scope", "root"
            ]))
            .unwrap_err()
            .code,
            EXIT_INVALID_INPUT
        );
    }

    #[test]
    fn limits_are_never_consumed_as_option_values() {
        for flag in ["--stack-id", "--ttl-seconds"] {
            assert!(parse(&args(&["token", "create", "--name", flag])).is_err());
        }
        assert_eq!(
            parse(&args(&[
                "token",
                "create",
                "--name",
                "agent",
                "--stack-id",
                "team/shop",
                "--ttl-seconds",
                "4294967295"
            ]))
            .unwrap(),
            Action::Create {
                name: "agent".into(),
                scope: Scope::Read,
                stack_id: Some("team/shop".into()),
                ttl_seconds: Some(u32::MAX),
            }
        );
    }

    #[test]
    fn run_lists_tokens_without_secrets() {
        let dir = std::env::temp_dir().join(format!("vzctl-cli-mcp-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let store = TokenStore::new(dir.join("tokens.json"));
        let created = run(
            &Action::Create {
                name: "a".into(),
                scope: Scope::Control,
                stack_id: None,
                ttl_seconds: None,
            },
            &store,
        )
        .unwrap();
        let secret = created.payload["token"]["secret"]
            .as_str()
            .unwrap()
            .to_string();
        let listed = run(&Action::List, &store).unwrap();
        assert_eq!(listed.payload["tokens"][0]["scope"], "control");
        assert!(!listed.payload.to_string().contains(&secret));
        let id = listed.payload["tokens"][0]["id"]
            .as_str()
            .unwrap()
            .to_string();
        assert!(run(&Action::Revoke { id: id.clone() }, &store).is_ok());
        assert_eq!(
            run(&Action::Revoke { id }, &store).unwrap_err().code,
            EXIT_INVALID_INPUT
        );
        let _ = std::fs::remove_dir_all(&dir);
    }
}
