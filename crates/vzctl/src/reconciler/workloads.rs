//! Docker workloads as plan resources of their own: a declared container is
//! `docker_container` `{vm}/{name}`, a Compose entry is `compose_project`
//! `{vm}/{project}`. The VM spec leaves them out, so workload changes never
//! update (or recreate) the Docker VM.
//!
//! Older stack state still carries workloads inside the VM spec. Planning
//! derives their resources from it and ignores the fields when comparing VMs,
//! so the first apply after the upgrade neither recreates the VM nor misses
//! removed workloads.
use super::*;

pub(super) const CONTAINER_KIND: &str = "docker_container";
pub(super) const COMPOSE_KIND: &str = "compose_project";

/// VM spec fields planned as workload resources instead.
const WORKLOAD_FIELDS: [&str; 2] = ["containers", "composeFiles"];

/// VM spec fields that change without replacing the VM, and what happens then.
const IN_PLACE_FIELDS: [(&str, &str); 2] = [
    ("graphics", "graphics change takes effect on next VM start"),
    (
        "mounts",
        "mounts changed; the VM keeps running and its disk stays",
    ),
];

/// Whether `kind` is a Docker workload resource.
pub(super) fn is_workload(kind: &str) -> bool {
    matches!(kind, CONTAINER_KIND | COMPOSE_KIND)
}

/// Desired workload resources of one VM as `(kind, name, spec)`.
pub(super) fn vm_workloads(vm_key: &str, vm: &VmConfig) -> Vec<(&'static str, String, Value)> {
    let containers = vm
        .containers
        .iter()
        .map(|(name, container)| (CONTAINER_KIND, format!("{vm_key}/{name}"), json!(container)));
    let compose = vm.compose_files.iter().map(|compose| {
        (
            COMPOSE_KIND,
            format!("{vm_key}/{}", compose.project_name(vm_key)),
            json!(compose),
        )
    });
    containers.chain(compose).collect()
}

/// VM spec without its Docker workloads and without `host`: naming the Mac a
/// VM already runs on must not recreate it.
pub(super) fn vm_core_spec(vm: &VmConfig) -> Value {
    let mut spec = strip_workloads(json!(vm));
    if let Some(spec) = spec.as_object_mut() {
        spec.remove("host");
    }
    spec
}

/// Compare stored VM specs without Docker workloads, which have their own resources.
pub(super) fn vm_core_change(current: Option<&String>, wanted: Option<&String>) -> SpecChange {
    let parse = |spec: Option<&String>| {
        spec.and_then(|s| serde_json::from_str(s).ok())
            .map(strip_workloads)
    };
    if current == wanted {
        return SpecChange::Unchanged;
    }
    let (Some(mut before), Some(mut after)) = (parse(current), parse(wanted)) else {
        return SpecChange::Other;
    };
    if before == after {
        return SpecChange::Unchanged;
    }
    if let (Some(a), Some(b)) = (before.as_object_mut(), after.as_object_mut()) {
        let effects = IN_PLACE_FIELDS
            .into_iter()
            .filter(|(field, _)| a.remove(*field) != b.remove(*field))
            .map(|(_, effect)| effect)
            .collect::<Vec<_>>();
        if a == b {
            return SpecChange::InPlace(effects.join("; "));
        }
    }
    SpecChange::Other
}

fn strip_workloads(mut spec: Value) -> Value {
    if let Some(object) = spec.as_object_mut() {
        for field in WORKLOAD_FIELDS {
            object.remove(field);
        }
    }
    spec
}

/// Add workload resources derived from VM specs of older state that still
/// embed them. VMs that already have workload resources stay untouched.
pub(super) fn with_legacy_workloads(mut actual: Vec<Resource>) -> Vec<Resource> {
    let mut derived = Vec::new();
    for vm in actual.iter().filter(|resource| resource.kind == "vm") {
        let vm_key = vm.name.rsplit('/').next().unwrap_or(&vm.name);
        let prefix = format!("{vm_key}/");
        let migrated = actual
            .iter()
            .any(|resource| is_workload(&resource.kind) && resource.name.starts_with(&prefix));
        let Some(config) = vm
            .labels
            .get("spec")
            .and_then(|spec| serde_json::from_str::<VmConfig>(spec).ok())
        else {
            continue;
        };
        if migrated {
            continue;
        }
        for (kind, name, spec) in vm_workloads(vm_key, &config) {
            let mut labels = vm.labels.clone();
            labels.insert("spec".into(), spec.to_string());
            derived.push(Resource {
                kind: kind.into(),
                name,
                labels,
                state: "running".into(),
            });
        }
    }
    actual.extend(derived);
    actual
}

/// Whether a consumer of a new binding may already run, so adding its
/// binding mount recreates it. Unreadable VM state counts as "may run".
pub(super) fn binding_consumer_may_exist(binding: &Resource, actual: &[Resource]) -> bool {
    let (Some((vm, _container)), Some(project)) =
        (binding.name.split_once('/'), binding.labels.get("project"))
    else {
        return actual.iter().any(|resource| resource.kind == "vm");
    };
    // Compose state lists files, not their services: any project may hold it.
    let compose_prefix = format!("{vm}/");
    let declared = actual.iter().any(|resource| {
        (resource.kind == CONTAINER_KIND && resource.name == binding.name)
            || (resource.kind == COMPOSE_KIND && resource.name.starts_with(&compose_prefix))
    });
    declared || previous_vm_spec_unreadable(project, vm, actual)
}

fn previous_vm_spec_unreadable(project: &str, vm: &str, actual: &[Resource]) -> bool {
    let runtime_id = format!("{project}/{vm}");
    actual
        .iter()
        .find(|resource| {
            resource.kind == "vm"
                && (resource.name == runtime_id
                    || (resource.name == vm
                        && resource
                            .labels
                            .get("project")
                            .is_none_or(|owner| owner == project)))
        })
        .is_some_and(|resource| {
            resource
                .labels
                .get("spec")
                .and_then(|spec| serde_json::from_str::<VmConfig>(spec).ok())
                .is_none()
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn environment() -> Environment {
        config::validate_path(
            &Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("tests/fixtures/validate/valid-docker-containers.yaml"),
        )
        .unwrap()
    }

    fn kinds(plan: &Plan) -> Vec<(&str, &str, &str)> {
        plan.actions
            .iter()
            .map(|action| (action.kind.as_str(), action.name.as_str(), action.action))
            .collect()
    }

    #[test]
    fn desired_vm_spec_leaves_workloads_to_their_own_resources() {
        let resources = desired_resources(&environment()).unwrap();
        let vm = resources.iter().find(|r| r.kind == "vm").unwrap();
        assert!(!vm.labels["spec"].contains("redis"));
        assert!(resources
            .iter()
            .any(|r| r.kind == CONTAINER_KIND && r.name == "docker/redis"));
        assert!(resources
            .iter()
            .any(|r| r.kind == COMPOSE_KIND && r.name == "docker/docker-compose"));
    }

    #[test]
    fn workload_changes_plan_only_the_workload() {
        let before = environment();
        let mut after = before.clone();
        let docker = after.spec.vms.get_mut("docker").unwrap();
        docker.containers.get_mut("redis").unwrap().image = Some("redis:8".into());
        docker.compose_files[0] =
            serde_yaml::from_str("{file: compose.yaml, build: always}").unwrap();
        let plan = build_plan(
            Mode::Apply,
            desired_resources(&after).unwrap(),
            desired_resources(&before).unwrap(),
        );
        assert_eq!(
            kinds(&plan),
            [
                (COMPOSE_KIND, "docker/docker-compose", "update"),
                (CONTAINER_KIND, "docker/redis", "update"),
            ]
        );
        assert!(plan.actions.iter().all(|action| !action.breaking));
    }

    #[test]
    fn migrated_state_is_not_expanded_again() {
        let environment = environment();
        let mut actual = desired_resources(&environment).unwrap();
        // A VM spec that still embeds a container the workload resources dropped.
        let vm = actual.iter_mut().find(|r| r.kind == "vm").unwrap();
        vm.labels.insert(
            "spec".into(),
            json!(environment.spec.vms["docker"]).to_string(),
        );
        actual.retain(|r| !(r.kind == CONTAINER_KIND && r.name == "docker/redis"));
        let expanded = with_legacy_workloads(actual.clone());
        assert_eq!(expanded.len(), actual.len());
    }

    #[test]
    fn vm_comparison_ignores_workload_fields_only() {
        let core = r#"{"disk":"40G","containers":{"a":{}},"composeFiles":["x.yaml"]}"#.to_string();
        let stripped = r#"{"disk":"40G"}"#.to_string();
        let resized = r#"{"disk":"80G"}"#.to_string();
        assert_eq!(
            vm_core_change(Some(&core), Some(&stripped)),
            SpecChange::Unchanged
        );
        assert_eq!(
            vm_core_change(Some(&core), Some(&resized)),
            SpecChange::Other
        );
        assert_eq!(
            vm_core_change(Some(&"not json".to_string()), Some(&stripped)),
            SpecChange::Other
        );
    }
}
