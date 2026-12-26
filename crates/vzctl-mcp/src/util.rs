//! Shared helpers for MCP tool handlers.

use crate::api::ApiClient;
use serde_json::Value;

pub fn json_pretty(value: &Value) -> String {
    serde_json::to_string_pretty(value).unwrap_or_else(|_| value.to_string())
}

pub fn api_json(client: &ApiClient, path: &str) -> Result<String, String> {
    Ok(json_pretty(&client.get_json(path)?))
}

// Restrict this to GETs that run a CLI worker. Diagnostics such as doctor
// intentionally report degraded status as readable data.
pub fn api_worker_json(client: &ApiClient, path: &str) -> Result<String, String> {
    worker_result(client.get_json(path)?)
}

pub fn api_post_json(
    client: &ApiClient,
    path: &str,
    body: Option<&Value>,
) -> Result<String, String> {
    worker_result(client.post_json(path, body)?)
}

pub fn api_delete_json(client: &ApiClient, path: &str) -> Result<String, String> {
    worker_result(client.delete_json(path)?)
}

// Worker routes return CLI envelopes over HTTP 200, even on failure. Preserve
// the structured diagnostic and let rmcp mark the tool result as an error.
fn worker_result(value: Value) -> Result<String, String> {
    let failed = value["status"] == "fail"
        || (value["command"].is_string()
            && value["exit_code"].as_i64().is_some_and(|code| code != 0));
    if failed {
        Err(json_pretty(&value))
    } else {
        Ok(json_pretty(&value))
    }
}
