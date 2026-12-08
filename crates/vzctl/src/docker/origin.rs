//! Where a running container comes from, derived from its labels: a declared
//! stack container (`vzctl.dev/managed`), a Compose service
//! (`com.docker.compose.*`) or anything else (`manual`).
use super::containers::{LABEL_BUILD_CONTEXT, LABEL_MANAGED};
use serde_json::{Map, Value as JsonValue};
use std::collections::BTreeMap;

const COMPOSE_PROJECT: &str = "com.docker.compose.project";
const COMPOSE_SERVICE: &str = "com.docker.compose.service";

pub(super) type Labels = BTreeMap<String, String>;

/// Origin fields of one container row: `source` (`stack` | `compose` |
/// `manual`) plus `composeProject`, `service` or `builtFrom` when known.
pub(super) fn origin(labels: &Labels) -> Map<String, JsonValue> {
    let mut fields = Map::new();
    let mut put = |key: &str, value: &str| {
        fields.insert(key.into(), JsonValue::String(value.into()));
    };
    if labels.get(LABEL_MANAGED).map(String::as_str) == Some("true") {
        put("source", "stack");
        if let Some(context) = labels.get(LABEL_BUILD_CONTEXT) {
            put("builtFrom", context);
        }
    } else if let Some(project) = labels.get(COMPOSE_PROJECT) {
        put("source", "compose");
        put("composeProject", project);
        if let Some(service) = labels.get(COMPOSE_SERVICE) {
            put("service", service);
        }
    } else {
        put("source", "manual");
    }
    fields
}

/// Labels of a `docker ps --format '{{json .}}'` row (`k=v,k=v`). Values with
/// commas are cut short; [`inspect_labels`] is exact.
pub(super) fn ps_labels(row: &JsonValue) -> Labels {
    row.get("Labels")
        .and_then(JsonValue::as_str)
        .unwrap_or_default()
        .split(',')
        .filter_map(|pair| pair.split_once('='))
        .map(|(key, value)| (key.to_string(), value.to_string()))
        .collect()
}

/// Labels of a `docker inspect` entry (`Config.Labels`).
pub(super) fn inspect_labels(entry: &JsonValue) -> Labels {
    entry
        .pointer("/Config/Labels")
        .and_then(JsonValue::as_object)
        .into_iter()
        .flatten()
        .filter_map(|(key, value)| Some((key.clone(), value.as_str()?.to_string())))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn source(labels: &[(&str, &str)]) -> JsonValue {
        let labels = labels
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        JsonValue::Object(origin(&labels))
    }

    #[test]
    fn stack_containers_report_their_build_context() {
        assert_eq!(
            source(&[
                ("vzctl.dev/managed", "true"),
                ("vzctl.dev/build-context", "build/api")
            ]),
            json!({"source": "stack", "builtFrom": "build/api"})
        );
        assert_eq!(
            source(&[("vzctl.dev/managed", "true")]),
            json!({"source": "stack"})
        );
    }

    #[test]
    fn compose_services_report_project_and_service() {
        assert_eq!(
            source(&[
                ("com.docker.compose.project", "docker-compose"),
                ("com.docker.compose.service", "web")
            ]),
            json!({"source": "compose", "composeProject": "docker-compose", "service": "web"})
        );
    }

    #[test]
    fn everything_else_is_manual() {
        assert_eq!(source(&[]), json!({"source": "manual"}));
        assert_eq!(
            source(&[("vzctl.dev/managed", "false")]),
            json!({"source": "manual"})
        );
    }

    #[test]
    fn ps_and_inspect_labels_parse() {
        let row = json!({"Labels": "com.docker.compose.project=app,com.docker.compose.project.config_files=/a.yaml,/b.yaml"});
        let labels = ps_labels(&row);
        assert_eq!(labels["com.docker.compose.project"], "app");
        assert_eq!(labels["com.docker.compose.project.config_files"], "/a.yaml");
        let entry = json!({"Config": {"Labels": {"vzctl.dev/managed": "true", "n": 1}}});
        assert_eq!(
            inspect_labels(&entry),
            Labels::from([("vzctl.dev/managed".into(), "true".into())])
        );
        assert!(inspect_labels(&json!({"Config": {"Labels": null}})).is_empty());
    }
}
