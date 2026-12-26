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
    let before = json!({"from":"base","cloudInit":"a.yaml"});
    for (field, value) in [
        ("from", json!("other")),
        ("cloudInit", json!("b.yaml")),
        ("cloudInit", Value::Null),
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
    let wanted = json!({"disk":"8G","from":"base","cloudInit":"a.yaml"});
    for old in [json!({}), json!({"disk":"8G"})] {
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

fn sealed_image(state: &Path, bytes: u64) -> PathBuf {
    let images = state.join("images");
    fs::create_dir_all(images.join("sealed")).unwrap();
    fs::create_dir_all(images.join("aliases")).unwrap();
    let relative = "sealed/ubuntu-latest@v1.raw";
    let raw = images.join(relative);
    fs::File::create(&raw).unwrap().set_len(bytes).unwrap();
    let source_path = fs::canonicalize(raw).unwrap();
    let marker = crate::image_cli::seal_marker_path(&images, &source_path);
    crate::image_cli::write_seal_marker_and_lock(&crate::ImageSealResult {
        name: "ubuntu-latest".into(),
        source_path,
        image_format: "raw".into(),
        marker_path: marker.clone(),
        already_sealed: false,
    })
    .unwrap();
    let alias = json!({
        "apiVersion":"vzctl.dev/image-alias/v1",
        "tags":{"v1":{"sealed":true, "sealed_image":{"path":relative, "marker":marker}}}
    });
    fs::write(images.join("aliases/ubuntu-latest.json"), alias.to_string()).unwrap();
    marker
}

#[test]
fn locked_create_uses_the_verified_sealed_file_without_resolving_the_alias_again() {
    let mut environment = scoped_network_environment();
    environment.spec.vms.retain(|name, _| name == "kube-server");
    with_state_dir(|state| {
        let images = state.join("images");
        sealed_image(state, 16);
        let path = images
            .join("sealed/ubuntu-latest@v1.raw")
            .canonicalize()
            .unwrap();
        let file = images.join("aliases/ubuntu-latest.json");
        let mut alias: Value = serde_json::from_slice(&fs::read(&file).unwrap()).unwrap();
        let sha = hex::encode(Sha256::digest([0; 16]));
        alias["canonical_alias"] = json!("ubuntu-latest");
        alias["image"] = json!({"sha256": "0".repeat(64)});
        alias["tags"]["v1"]["sealed_image"]["sha256"] = json!(sha);
        fs::write(&file, alias.to_string()).unwrap();
        let lock = json!({
            "apiVersion":"vzctl.dev/stack-lock/v1", "sources":{},
            "images":{"ubuntu-base":{
                "from":"ubuntu-latest", "canonical_alias":"ubuntu-latest", "tag":"v1",
                "sha256":"0".repeat(64), "sealed_sha256":sha
            }}
        });
        fs::write(state.join("hypernetwork.lock.json"), lock.to_string()).unwrap();
        let mut plan = no_plan();
        plan.pins = Some(lock::check(state, &environment).unwrap());
        fs::remove_file(file).unwrap();
        let mut progress = ProgressReporter::new(ProgressMode::Off, None, &[]);
        let result = ensure_vms_with(
            &environment,
            &plan,
            state,
            &state.join("unused.sock"),
            &mut progress,
            &images,
            |args, _| {
                assert_eq!(&args[..4], ["vm", "create", VM, "--from"]);
                assert_eq!(Path::new(args[4]), path);
                Err(Failure::new(EXIT_OPERATION, "fake create reached"))
            },
        );
        assert_eq!(result.unwrap_err().message, "fake create reached");
    });
}

/// Simulate a running VM and its replacement, without invoking a real create.
fn replacement(
    action_name: &'static str,
    fingerprint: Option<&str>,
    prepare: impl FnOnce(&Path, &mut VmConfig),
) -> (Result<(), Failure>, Vec<String>, bool) {
    let mut environment = scoped_network_environment();
    environment.spec.vms.retain(|name, _| name == "kube-server");
    with_state_dir(|state| {
        prepare(state, environment.spec.vms.get_mut("kube-server").unwrap());
        let directory = state.join("vms").join(VM);
        let manifest = directory.join("vm.json");
        let disk = directory.join("root.raw");
        fs::create_dir_all(&directory).unwrap();
        fs::write(&disk, b"old data").unwrap();
        let bundle = json!({
            "managed-by": "vzctl",
            "disks": {"root": {"size_gib": 20}},
            "roles": [],
            "identity": {"nics": [{"address": "10.90.0.10"}]},
        });
        fs::write(&manifest, bundle.to_string()).unwrap();
        if let Some(fingerprint) = fingerprint {
            record_creation(VM, fingerprint).unwrap();
        }
        let original = fs::read(&manifest).unwrap();
        let mut created = false;
        let (result, calls) = network_rpc_requests(json!({"running":[VM]}), |socket| {
            let mut progress = ProgressReporter::new(ProgressMode::Off, None, &[]);
            let plan = action(action_name, "vm", VM, true);
            ensure_vms_with(
                &environment,
                &plan,
                state,
                socket,
                &mut progress,
                &state.join("images"),
                |args, _| {
                    assert_eq!(&args[..3], ["vm", "create", VM]);
                    let _mutation = crate::vm::lock_bundle(VM).unwrap();
                    assert!(!directory.exists());
                    fs::create_dir_all(&directory).unwrap();
                    fs::write(&manifest, bundle.to_string()).unwrap();
                    created = true;
                    Ok(json!({}))
                },
            )
        });
        if created {
            let vm = &environment.spec.vms["kube-server"];
            let expected = creation_fingerprint(vm, state).unwrap();
            assert!(created_from(&directory, &expected).unwrap());
        } else {
            assert_eq!(fs::read(&disk).unwrap(), b"old data");
            if result.is_err() {
                assert_eq!(fs::read(&manifest).unwrap(), original);
            }
        }
        let methods = methods(&calls).into_iter().map(String::from).collect();
        (result, methods, created)
    })
}

fn assert_rejected(
    action_name: &'static str,
    message: &str,
    prepare: impl FnOnce(&Path, &mut VmConfig),
) {
    let (result, methods, created) = replacement(action_name, None, prepare);
    let error = result.unwrap_err();
    assert!(error.message.contains(message), "{}", error.message);
    assert!(methods.is_empty(), "{methods:?}");
    assert!(!created);
}

#[test]
fn rejected_image_or_disk_size_keeps_the_running_vm_and_disk() {
    assert_rejected("recreate", "missing after ensure_images", |_, _| {});
    assert_rejected("recreate", "invalid seal marker", |state, _| {
        fs::write(sealed_image(state, 512), b"invalid").unwrap();
    });
    assert_rejected("update", "at least 2 GiB", |state, vm| {
        vm.disk = "1G".into();
        sealed_image(state, (1 << 30) + 1);
    });
}

#[test]
fn missing_or_invalid_cloud_init_keeps_the_running_vm_and_disk() {
    for (contents, error) in [
        (None, "cannot read cloud-init"),
        (
            Some("#cloud-config\npackages: ["),
            "invalid cloud-init YAML",
        ),
    ] {
        assert_rejected("recreate", error, |state, vm| {
            sealed_image(state, 512);
            vm.cloud_init = Some("user-data.yaml".into());
            if let Some(contents) = contents {
                fs::write(state.join("user-data.yaml"), contents).unwrap();
            }
        });
    }
}

#[test]
fn confirmed_recreate_replaces_a_bundle_of_unknown_or_other_origin() {
    for fingerprint in [None, Some("outdated")] {
        let (result, methods, created) = replacement("recreate", fingerprint, |state, vm| {
            sealed_image(state, 512);
            vm.cloud_init = Some("user-data.yaml".into());
            fs::write(
                state.join("user-data.yaml"),
                "#cloud-config\npackages: [git]",
            )
            .unwrap();
        });
        result.unwrap();
        assert!(created);
        assert_eq!(methods, ["vm.stop", "vm.list"]);
    }
}

#[test]
fn retried_recreate_keeps_the_vm_that_was_already_replaced() {
    let vm = &scoped_network_environment().spec.vms["kube-server"];
    let fingerprint = creation_fingerprint(vm, Path::new("/")).unwrap();
    let (result, methods, created) = replacement("recreate", Some(&fingerprint), |_, _| {});
    result.unwrap();
    assert!(!created);
    assert!(methods.is_empty(), "{methods:?}");
}
