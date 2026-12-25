//! Read-only debug data sources (`observability.dataSources`): Postgres, MySQL, NATS.

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;

use crate::util::json_pretty;
use crate::VzctlMcp;

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct DebugStackPathParams {
    stack_path: String,
    #[serde(default)]
    source_type: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct DebugSourceParams {
    stack_path: String,
    #[serde(default)]
    source: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct DebugSqlQueryParams {
    stack_path: String,
    sql: String,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    max_rows: Option<u32>,
    #[serde(default)]
    timeout_ms: Option<u64>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct DebugNatsSubParams {
    stack_path: String,
    subject: String,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    count: Option<u32>,
    #[serde(default)]
    timeout_ms: Option<u64>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct DebugNatsKvGetParams {
    stack_path: String,
    bucket: String,
    key: String,
    #[serde(default)]
    source: Option<String>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct DebugNatsKvWatchParams {
    stack_path: String,
    bucket: String,
    #[serde(default)]
    key: Option<String>,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    timeout_ms: Option<u64>,
}

/// Turns a set option into its flag and value.
fn option(flag: &str, value: Option<impl ToString>) -> Vec<String> {
    value.map_or_else(Vec::new, |value| vec![flag.into(), value.to_string()])
}

impl VzctlMcp {
    /// Runs `vzctl debug <command> -C <stack_path> --format json <rest>`.
    fn debug_json(
        &self,
        command: &[&str],
        stack_path: &str,
        rest: &[Vec<String>],
    ) -> Result<String, String> {
        let mut args = vec!["debug"];
        args.extend(command);
        args.extend(["-C", stack_path, "--format", "json"]);
        args.extend(rest.iter().flatten().map(String::as_str));
        Ok(json_pretty(&self.cli.run_json(&args)?))
    }

    /// Runs a read-only query; the SQL follows `--` so it is never parsed as a flag.
    fn debug_query(&self, engine: &str, params: DebugSqlQueryParams) -> Result<String, String> {
        self.debug_json(
            &[engine, "query"],
            &params.stack_path,
            &[
                option("--source", params.source),
                option("--max-rows", params.max_rows),
                option("--timeout-ms", params.timeout_ms),
                vec!["--".into(), params.sql],
            ],
        )
    }
}

#[tool_router(router = debug_router, vis = "pub(crate)")]
impl VzctlMcp {
    #[tool(
        description = "List observability.dataSources for a stack directory.",
        annotations(read_only_hint = true)
    )]
    fn debug_sources_list(
        &self,
        Parameters(DebugStackPathParams {
            stack_path,
            source_type,
        }): Parameters<DebugStackPathParams>,
    ) -> Result<String, String> {
        self.debug_json(
            &["sources", "list"],
            &stack_path,
            &[option("--type", source_type)],
        )
    }

    #[tool(
        description = "Check debug via-VM prerequisites (psql/mysql/nats in PATH).",
        annotations(read_only_hint = true)
    )]
    fn debug_doctor(
        &self,
        Parameters(DebugStackPathParams { stack_path, .. }): Parameters<DebugStackPathParams>,
    ) -> Result<String, String> {
        self.debug_json(&["doctor"], &stack_path, &[])
    }

    #[tool(
        description = "Read-only Postgres query via configured via-VM.",
        annotations(read_only_hint = true)
    )]
    fn debug_postgres_query(
        &self,
        Parameters(params): Parameters<DebugSqlQueryParams>,
    ) -> Result<String, String> {
        self.debug_query("postgres", params)
    }

    #[tool(
        description = "Read-only MySQL query via configured via-VM.",
        annotations(read_only_hint = true)
    )]
    fn debug_mysql_query(
        &self,
        Parameters(params): Parameters<DebugSqlQueryParams>,
    ) -> Result<String, String> {
        self.debug_query("mysql", params)
    }

    #[tool(
        description = "List NATS streams (read-only) via configured via-VM.",
        annotations(read_only_hint = true)
    )]
    fn debug_nats_streams(
        &self,
        Parameters(DebugSourceParams { stack_path, source }): Parameters<DebugSourceParams>,
    ) -> Result<String, String> {
        self.debug_json(
            &["nats", "streams"],
            &stack_path,
            &[option("--source", source)],
        )
    }

    #[tool(
        description = "Batch-subscribe to a NATS subject (read-only).",
        annotations(read_only_hint = true)
    )]
    fn debug_nats_subscribe(
        &self,
        Parameters(DebugNatsSubParams {
            stack_path,
            subject,
            source,
            count,
            timeout_ms,
        }): Parameters<DebugNatsSubParams>,
    ) -> Result<String, String> {
        self.debug_json(
            &["nats", "sub"],
            &stack_path,
            &[
                option("--subject", Some(subject)),
                option("--source", source),
                option("--count", count),
                option("--timeout-ms", timeout_ms),
            ],
        )
    }

    #[tool(
        description = "Read a NATS KV entry (read-only).",
        annotations(read_only_hint = true)
    )]
    fn debug_nats_kv_get(
        &self,
        Parameters(DebugNatsKvGetParams {
            stack_path,
            bucket,
            key,
            source,
        }): Parameters<DebugNatsKvGetParams>,
    ) -> Result<String, String> {
        self.debug_json(
            &["nats", "kv", "get"],
            &stack_path,
            &[
                option("--bucket", Some(bucket)),
                option("--key", Some(key)),
                option("--source", source),
            ],
        )
    }

    #[tool(
        description = "Watch NATS KV changes until timeout (read-only).",
        annotations(read_only_hint = true)
    )]
    fn debug_nats_kv_watch(
        &self,
        Parameters(DebugNatsKvWatchParams {
            stack_path,
            bucket,
            key,
            source,
            timeout_ms,
        }): Parameters<DebugNatsKvWatchParams>,
    ) -> Result<String, String> {
        self.debug_json(
            &["nats", "kv", "watch"],
            &stack_path,
            &[
                option("--bucket", Some(bucket)),
                option("--key", key),
                option("--source", source),
                option("--timeout-ms", timeout_ms),
            ],
        )
    }
}
