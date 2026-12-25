//! Changes of settings a VM only takes over when it is created.
use super::drift::{action, methods, with_state_dir};
use super::*;

const VM: &str = "kube-lab/kube-server";

fn vm_spec(spec: Value) -> Resource {
    resource("vm", "lab/web", &spec.to_string(), "running")
}

fn seed_input(sha: &str, labelled: bool) -> Resource {
    let spec = json!({ "sha256": sha }).to_string();
    let mut input = resource("input", "/stack/user-data.yaml", &spec, "active");
    if labelled {
        let label = ("cloud_init_of".to_string(), "lab/db,lab/web".to_string());
        input.labels.extend([label]);
    }
    input
}

fn vm_actions(mode: Mode, desired: Vec<Resource>, actual: Vec<Resource>) -> Vec<PlanAction> {
    let mut actions = build_plan(mode, desired, actual).actions;
    actions.retain(|action| action.kind == "vm" && action.action != "stop");
    actions
}

#[test]
fn create_only_changes_are_refused_with_vm_and_field() {
    let before =
        json!({"from":"base","cloudInit":"a.yaml","mounts":[{"source":"src","target":"/srv"}]});
    for (field, value) in [
        ("from", json!("other")),
        ("cloudInit", json!("b.yaml")),
        ("cloudInit", Value::Null),
        ("mounts", json!([])),
        (
            "mounts",
            json!([{"source":"src","target":"/srv","readOnly":true}]),
        ),
    ] {
        let mut after = before.clone();
        after[field] = value;
        let actions = vm_actions(
            Mode::Apply,
            vec![vm_spec(after)],
            vec![vm_spec(before.clone())],
        );
        assert_eq!(actions[0].action, "recreate");
        let refused = authorize_breaking(false, &actions, |_| Ok(false)).unwrap_err();
        let named = format!("recreate vm lab/web: {field} changed");
        assert!(refused.message.contains(&named), "{}", refused.message);
        assert!(refused.message.contains("--force"));
    }
}

#[test]
fn edited_cloud_init_file_recreates_its_vm_only_on_apply() {
    let vm = vm_spec(json!({"from":"base","cloudInit":"user-data.yaml"}));
    let desired = vec![vm.clone(), seed_input("new", true)];
    for recorded_by_older_version in [true, false] {
        let actual = vec![vm.clone(), seed_input("old", !recorded_by_older_version)];
        let actions = vm_actions(Mode::Apply, desired.clone(), actual.clone());
        assert!(actions[0].reason.starts_with("cloudInit changed"));
        assert!(actions[0].breaking);
        for mode in [Mode::Up, Mode::Down] {
            assert!(vm_actions(mode, desired.clone(), actual.clone()).is_empty());
            let recorded = recorded_resources(mode, &desired, actual.clone());
            assert_eq!(vm_actions(Mode::Apply, desired.clone(), recorded).len(), 1);
        }
        let notice = unapplied_vm_changes(&desired, &actual).unwrap();
        assert!(notice.contains("lab/web (cloudInit changed"), "{notice}");
    }
    assert!(vm_actions(Mode::Apply, desired.clone(), desired.clone()).is_empty());
    assert!(unapplied_vm_changes(&desired, &desired).is_none());
}

#[test]
fn state_of_older_versions_never_asks_for_a_recreate() {
    let wanted = json!({
        "disk":"8G","from":"base","cloudInit":"a.yaml",
        "mounts":[{"source":"b","target":"/b","readOnly":false},{"source":"a","target":"/a","readOnly":false}]
    });
    let reordered = json!({
        "disk":"4G","from":"base","cloudInit":"a.yaml",
        "mounts":[{"source":"a","target":"/a"},{"source":"b","target":"/b"}]
    });
    for old in [json!({}), json!({"disk":"8G"}), reordered] {
        let actions = vm_actions(
            Mode::Apply,
            vec![vm_spec(wanted.clone()), seed_input("new", true)],
            vec![vm_spec(old)],
        );
        assert!(actions.iter().all(|action| action.action == "update"));
    }
}

#[test]
fn cloud_init_inputs_name_the_vms_they_seed() {
    let root = tempfile::tempdir().unwrap();
    fs::write(root.path().join("user-data.yaml"), "#cloud-config\n").unwrap();
    let mut environment = scoped_network_environment();
    environment.spec.kubernetes.clusters.clear();
    let vm = environment.spec.vms.get_mut("kube-server").unwrap();
    vm.cloud_init = Some("user-data.yaml".into());
    let mut resources = Vec::new();
    append_input_resources(&environment, root.path(), root.path(), &mut resources).unwrap();
    assert_eq!(resources.len(), 1);
    assert_eq!(resources[0].labels["cloud_init_of"], VM);
}

/// Runs `ensure_vms` for a confirmed recreate of a bundle with matching
/// hardware; returns the result, the RPC methods and whether the VM survived.
fn recreate(fingerprint: Option<String>) -> (Result<(), Failure>, Vec<String>, bool) {
    let mut environment = scoped_network_environment();
    environment.spec.vms.retain(|name, _| name == "kube-server");
    with_state_dir(|state| {
        let manifest = state.join("vms").join(VM).join("vm.json");
        fs::create_dir_all(manifest.parent().unwrap()).unwrap();
        let bundle = json!({
            "managed-by": "vzctl",
            "disks": {"root": {"size_gib": 20}},
            "roles": [],
            "identity": {"nics": [{"address": "10.90.0.10"}]},
        });
        fs::write(&manifest, bundle.to_string()).unwrap();
        if let Some(fingerprint) = fingerprint {
            record_creation(VM, &fingerprint).unwrap();
        }
        let (result, calls) = network_rpc_requests(json!({}), |socket| {
            let mut progress = ProgressReporter::new(ProgressMode::Off, None, &[]);
            let plan = action("recreate", "vm", VM, true);
            ensure_vms(&environment, &plan, state, socket, &mut progress)
        });
        let methods = methods(&calls).into_iter().map(String::from).collect();
        (result, methods, manifest.is_file())
    })
}

#[test]
fn confirmed_recreate_replaces_a_bundle_of_unknown_or_other_origin() {
    for fingerprint in [None, Some("outdated".to_string())] {
        let (result, methods, survived) = recreate(fingerprint);
        assert!(!survived);
        assert_eq!(methods, ["vm.stop", "vm.list"]);
        // The state directory holds no image, so creating the VM anew stops there.
        assert!(result.unwrap_err().message.contains("image"));
    }
}

#[test]
fn retried_recreate_keeps_the_vm_that_was_already_replaced() {
    let vm = &scoped_network_environment().spec.vms["kube-server"];
    let fingerprint = creation_fingerprint(vm, Path::new("/")).unwrap();
    let (result, methods, survived) = recreate(Some(fingerprint));
    result.unwrap();
    assert!(survived);
    assert!(methods.is_empty(), "{methods:?}");
}
