//! Rows of `vzctl docker ps`: normalized `docker ps` output, enriched with
//! container IPs and origin from `docker inspect`.
use super::exec::docker_output;
use super::origin::{inspect_labels, origin, ps_labels};
use serde_json::{json, Value as JsonValue};
use std::collections::HashMap;

/// Normalize `docker ps --format '{{json .}}'` output into container rows.
/// Origin fields come from the row's label string until [`enrich`] replaces
/// them with exact labels.
pub(super) fn rows(stdout: &str) -> Vec<JsonValue> {
    stdout
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .filter_map(|line| serde_json::from_str::<JsonValue>(line).ok())
        .map(row)
        .collect()
}

fn row(raw: JsonValue) -> JsonValue {
    let field = |upper: &str, alternative: &str| {
        raw.get(upper)
            .or_else(|| raw.get(alternative))
            .cloned()
            .unwrap_or(JsonValue::Null)
    };
    let mut row = json!({
        "id": field("ID", "Id"),
        "names": field("Names", "Name"),
        "image": field("Image", "Image"),
        "status": field("Status", "Status"),
        "state": field("State", "State"),
        "ports": field("Ports", "Ports"),
        "command": field("Command", "Command"),
        "ip": container_ip(&raw),
    });
    row.as_object_mut()
        .expect("row is an object")
        .extend(origin(&ps_labels(&raw)));
    row["raw"] = raw;
    row
}

fn container_ip(raw: &JsonValue) -> JsonValue {
    if let Some(ip) = raw.get("IPAddress").and_then(JsonValue::as_str) {
        if !ip.is_empty() {
            return JsonValue::String(ip.to_string());
        }
    }
    let ips = raw
        .pointer("/NetworkSettings/Networks")
        .and_then(JsonValue::as_object)
        .into_iter()
        .flat_map(|networks| networks.values())
        .filter_map(|net| net.get("IPAddress").and_then(JsonValue::as_str))
        .filter(|ip| !ip.is_empty())
        .collect::<Vec<_>>();
    JsonValue::String(ips.join(", "))
}

/// Replace IP and origin of each row with what `docker inspect` reports.
/// Rows stay as they are when inspect fails.
pub(super) fn enrich(
    mut containers: Vec<JsonValue>,
    context: &str,
    ssh_command: &str,
) -> Vec<JsonValue> {
    let ids = containers
        .iter()
        .filter_map(|c| c["id"].as_str())
        .filter(|id| !id.is_empty())
        .map(str::to_string)
        .collect::<Vec<_>>();
    if ids.is_empty() {
        return containers;
    }
    let mut args = vec!["inspect".to_string()];
    args.extend(ids);
    let Ok((0, stdout, _)) = docker_output(context, ssh_command, &args) else {
        return containers;
    };
    let inspected = by_short_id(&stdout);
    for container in &mut containers {
        let Some(entry) = container["id"]
            .as_str()
            .and_then(|id| inspected.get(short(id)))
        else {
            continue;
        };
        apply_inspect(container, entry);
    }
    containers
}

fn apply_inspect(container: &mut JsonValue, entry: &JsonValue) {
    let row = container.as_object_mut().expect("row is an object");
    row.retain(|key, _| !matches!(key.as_str(), "composeProject" | "service" | "builtFrom"));
    row.insert("ip".into(), container_ip(entry));
    row.extend(origin(&inspect_labels(entry)));
}

/// `docker inspect` entries keyed by their 12-character short ID.
fn by_short_id(stdout: &str) -> HashMap<String, JsonValue> {
    serde_json::from_str::<Vec<JsonValue>>(stdout)
        .unwrap_or_default()
        .into_iter()
        .filter_map(|entry| Some((short(entry["Id"].as_str()?).to_string(), entry)))
        .collect()
}

fn short(id: &str) -> &str {
    id.get(..12).unwrap_or(id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rows_normalize_fields_and_origin() {
        let stdout = r#"{"ID":"abcd1234","Names":"web","Image":"nginx","Status":"Up 1s","State":"running","Ports":"80/tcp","Command":"\"nginx\"","Labels":"com.docker.compose.project=app,com.docker.compose.service=web","NetworkSettings":{"Networks":{"bridge":{"IPAddress":"172.17.0.2"}}}}
{"ID":"efgh5678","Names":"db","Image":"postgres","Status":"Exited","State":"exited","Ports":"","Command":"\"postgres\""}
"#;
        let containers = rows(stdout);
        assert_eq!(containers.len(), 2);
        assert_eq!(containers[0]["id"], "abcd1234");
        assert_eq!(containers[0]["names"], "web");
        assert_eq!(containers[0]["ip"], "172.17.0.2");
        assert_eq!(containers[0]["source"], "compose");
        assert_eq!(containers[0]["composeProject"], "app");
        assert_eq!(containers[0]["service"], "web");
        assert_eq!(containers[1]["state"], "exited");
        assert_eq!(containers[1]["ip"], "");
        assert_eq!(containers[1]["source"], "manual");
    }

    #[test]
    fn inspect_replaces_ip_and_origin() {
        let mut row = rows(
            r#"{"ID":"0123456789ab","Labels":"com.docker.compose.project=app,com.docker.compose.service=web"}"#,
        )
        .remove(0);
        let inspected = by_short_id(
            r#"[{"Id":"0123456789abcdef","Config":{"Labels":{"vzctl.dev/managed":"true","vzctl.dev/build-context":"build/a,b"}},"NetworkSettings":{"Networks":{"lan":{"IPAddress":"10.95.0.3"}}}}]"#,
        );
        apply_inspect(&mut row, &inspected[short("0123456789ab")]);
        assert_eq!(row["ip"], "10.95.0.3");
        assert_eq!(row["source"], "stack");
        assert_eq!(row["builtFrom"], "build/a,b");
        assert!(row.get("composeProject").is_none() && row.get("service").is_none());
    }
}
