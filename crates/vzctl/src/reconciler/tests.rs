use super::*;
use std::time::{SystemTime, UNIX_EPOCH};

mod creation;
mod drift;
mod mounts;

/// A supervisor that answers with `snapshot`. VMs listed in its `running` are
/// up until stopped and, like in the real one, refuse network changes.
pub(super) fn network_rpc_requests(
    snapshot: Value,
    work: impl FnOnce(&Path) -> Result<(), Failure>,
) -> (Result<(), Failure>, Vec<Value>) {
    static NEXT_FIXTURE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let fixture = NEXT_FIXTURE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    use std::os::unix::net::UnixListener;
    let path = PathBuf::from(format!(
        "/tmp/vz-net-{fixture}-{}-{}.sock",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let listener = UnixListener::bind(&path).unwrap();
    let server = thread::spawn(move || {
        let mut requests = Vec::new();
        let mut running = snapshot["running"].as_array().cloned().unwrap_or_default();
        loop {
            let (mut stream, _) = listener.accept().unwrap();
            let mut line = String::new();
            BufReader::new(&stream).read_line(&mut line).unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            let vm_id = &request["params"]["vm_id"];
            let response = match request["method"].as_str().unwrap() {
                "net.list" => json!({ "result": snapshot }),
                "port.list" => json!({ "result": {"ports": []} }),
                "vm.list" => {
                    let record = |vm_id| json!({ "vm_id": vm_id, "state": "running" });
                    json!({ "result": running.iter().map(record).collect::<Vec<_>>() })
                }
                "net.attach" | "net.detach" if running.contains(vm_id) => {
                    json!({ "error": { "code": -32000, "message": "VM must be stopped" } })
                }
                method => {
                    running.retain(|running| method != "vm.stop" || running != vm_id);
                    json!({ "result": {} })
                }
            };
            writeln!(stream, "{response}").unwrap();
            if request["method"] == "test.done" {
                break;
            }
            requests.push(request);
        }
        requests
    });
    let result = work(&path);
    rpc(&path, "test.done", json!({})).unwrap();
    let requests = server.join().unwrap();
    fs::remove_file(path).unwrap();
    (result, requests)
}

fn force_networks(environment: &Environment, socket: &Path) -> Result<(), Failure> {
    let mut progress = ProgressReporter::new(ProgressMode::Off, None, &[]);
    ensure_networks(
        environment,
        true,
        &no_plan(),
        Path::new("."),
        socket,
        &mut progress,
    )
}

fn scoped_network_environment() -> Environment {
    config::validate_path(
        &PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/validate/valid-kubernetes.yaml"),
    )
    .unwrap()
}

fn no_plan() -> Plan {
    Plan {
        pins: None,
        actions: vec![],
        desired: vec![],
        actual: vec![],
    }
}

#[test]
fn graphics_changes_never_recreate_the_vm_or_hide_disk_changes() {
    let vm = |spec| resource("vm", "lab/desk", spec, "running");
    let headless = vm(r#"{"disk":"16G"}"#);
    let desktop = vm(r#"{"disk":"16G","graphics":true}"#);
    for (from, to) in [(&headless, &desktop), (&desktop, &headless)] {
        let plan = build_plan(Mode::Apply, vec![to.clone()], vec![from.clone()]);
        assert_eq!(plan.actions.len(), 1);
        assert_eq!(plan.actions[0].action, "update");
        assert!(!plan.actions[0].breaking);
    }
    let resized = vm(r#"{"disk":"32G","graphics":true}"#);
    let plan = build_plan(Mode::Apply, vec![resized], vec![headless]);
    assert!(plan.actions[0].breaking);
}

#[test]
fn enabling_graphics_preserves_existing_bundle_and_running_session() {
    let _guard = crate::test_env::lock();
    let state = tempfile::tempdir().unwrap();
    let mut before = scoped_network_environment();
    before.spec.vms.retain(|name, _| name == "kube-server");
    let mut after = before.clone();
    after.spec.vms.get_mut("kube-server").unwrap().graphics = true;
    let plan = build_plan(
        Mode::Apply,
        desired_resources(&after).unwrap(),
        desired_resources(&before).unwrap(),
    );
    let bundle = state.path().join("vms/kube-lab/kube-server");
    fs::create_dir_all(&bundle).unwrap();
    let manifest = bundle.join("vm.json");
    fs::write(
        &manifest,
        br#"{"managed-by":"vzctl","identity":{"instance_id":"original"},"resources":{"cpus":4}}"#,
    )
    .unwrap();
    let previous = std::env::var_os("VZCTL_STATE_DIR");
    std::env::set_var("VZCTL_STATE_DIR", state.path());
    let (result, calls) = network_rpc_requests(json!({}), |socket| {
        let mut progress = ProgressReporter::new(ProgressMode::Off, None, &[]);
        ensure_vms(&after, &plan, state.path(), socket, &mut progress)?;
        await_cloud_init(&after, &plan, socket, &mut progress)
    });
    match previous {
        Some(path) => std::env::set_var("VZCTL_STATE_DIR", path),
        None => std::env::remove_var("VZCTL_STATE_DIR"),
    }
    result.unwrap();
    assert!(calls.is_empty(), "unexpected runtime changes: {calls:?}");
    let updated: Value = serde_json::from_slice(&fs::read(manifest).unwrap()).unwrap();
    assert_eq!(updated["resources"]["graphics"], true);
    assert_eq!(updated["resources"]["cpus"], 4);
    assert_eq!(updated["identity"]["instance_id"], "original");
}

#[test]
fn apply_delete_and_forced_recreate_respect_bundle_mutation_lock() {
    let _env = crate::test_env::lock();
    let state = std::env::temp_dir().join(format!(
        "vz-apply-lock-{}-{}",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let previous = std::env::var_os("VZCTL_STATE_DIR");
    std::env::set_var("VZCTL_STATE_DIR", &state);
    let mut environment = scoped_network_environment();
    environment.spec.vms.retain(|name, _| name == "kube-server");
    let id = "kube-lab/kube-server";
    let bundle = state.join("vms").join(id);
    fs::create_dir_all(&bundle).unwrap();
    let manifest = bundle.join("vm.json");
    let original = br#"{"managed-by":"vzctl","identity":{"instance_id":"original"}}"#;
    fs::write(&manifest, original).unwrap();
    let held = crate::vm::lock_bundle(id).unwrap();
    for action in ["delete", "update"] {
        let plan = Plan {
            pins: None,
            actions: vec![PlanAction {
                action,
                kind: "vm".into(),
                name: id.into(),
                breaking: true,
                reason: "fixture".into(),
            }],
            desired: vec![],
            actual: vec![],
        };
        let (result, calls) = network_rpc_requests(json!({}), |socket| {
            ensure_vms(
                &environment,
                &plan,
                &state,
                socket,
                &mut ProgressReporter::new(ProgressMode::Off, None, &[]),
            )
        });
        assert!(result
            .unwrap_err()
            .message
            .contains("cannot lock VM bundle"));
        assert!(
            calls.is_empty(),
            "Apply must not stop another operation's VM"
        );
        assert_eq!(fs::read(&manifest).unwrap(), original);
    }
    drop(held);
    match previous {
        Some(path) => std::env::set_var("VZCTL_STATE_DIR", path),
        None => std::env::remove_var("VZCTL_STATE_DIR"),
    }
    fs::remove_dir_all(state).unwrap();
}

#[test]
fn stack_route_apply_always_transmits_its_project_scope() {
    let mut environment = scoped_network_environment();
    environment.spec.policies = serde_json::from_value(json!([{
        "name":"own-policy","network":"lan","forward":"deny-all","allow":[]
    }]))
    .unwrap();
    let (result, requests) = network_rpc_requests(json!({}), |socket| {
        apply_routes(&environment, &no_plan(), socket)
    });
    result.unwrap();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0]["method"], "route.apply");
    assert_eq!(requests[0]["params"]["project"], environment.spec.project);
    assert_eq!(requests[0]["params"]["routes"], json!([]));
}

#[test]
fn apply_reuses_pinned_sealed_image_with_old_or_missing_guest_toolkit() {
    let mut environment = scoped_network_environment();
    environment.spec.images = BTreeMap::from([(
        "base".into(),
        config::ImageConfig {
            from: "test-base".into(),
            role: config::ImageRole::Base,
            tag: Some("pinned".into()),
        },
    )]);
    let directory = std::env::temp_dir().join(format!(
        "vzctl-pinned-image-{}-{}",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir_all(directory.join("sealed")).unwrap();
    fs::create_dir_all(directory.join("aliases")).unwrap();
    let raw = directory.join("sealed/test-base@pinned.raw");
    let marker = directory.join("pinned.sealed.json");
    fs::write(&raw, b"immutable sealed bytes").unwrap();
    fs::write(&marker, b"{}").unwrap();
    for toolkit in [json!("0.0.1"), Value::Null] {
        let manifest = json!({
            "apiVersion":"vzctl.dev/image-alias/v1",
            "tags":{"pinned":{
                "sealed":true,
                "baked_image":{"agent_version":toolkit},
                "sealed_image":{"path":"sealed/test-base@pinned.raw","marker":marker}
            }}
        });
        let alias = directory.join("aliases/test-base.json");
        let original = serde_json::to_vec(&manifest).unwrap();
        fs::write(&alias, &original).unwrap();
        vm::ensure_images_from_cache(
            &environment,
            &directory,
            &mut ProgressReporter::new(ProgressMode::Off, None, &[]),
            |_, _| panic!("pinned sealed image must not trigger pull, bake, or seal"),
        )
        .unwrap();
        assert_eq!(fs::read(&raw).unwrap(), b"immutable sealed bytes");
        assert_eq!(fs::read(&alias).unwrap(), original);
    }
    fs::remove_dir_all(directory).unwrap();
}

#[test]
fn apply_pulls_untagged_images_without_bake_or_seal() {
    let mut environment = scoped_network_environment();
    environment.spec.images = BTreeMap::from([(
        "base".into(),
        config::ImageConfig {
            from: "ubuntu-24.04".into(),
            role: config::ImageRole::Base,
            tag: None,
        },
    )]);
    let directory = std::env::temp_dir().join(format!(
        "vzctl-upstream-image-{}-{}",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir_all(directory.join("aliases")).unwrap();
    let mut steps = Vec::new();
    vm::ensure_images_from_cache(
        &environment,
        &directory,
        &mut ProgressReporter::new(ProgressMode::Off, None, &[]),
        |args, _| {
            steps.push(args.join(" "));
            Ok(())
        },
    )
    .unwrap();
    assert_eq!(steps, ["image pull ubuntu-24.04 --format json"]);

    fs::create_dir_all(directory.join("objects")).unwrap();
    fs::write(directory.join("objects/up.raw"), b"upstream").unwrap();
    fs::write(
        directory.join("aliases/ubuntu-24.04.json"),
        json!({
            "apiVersion":"vzctl.dev/image-alias/v1",
            "canonical_alias":"ubuntu-24.04",
            "image":{"path":"objects/up.raw","format":"raw"}
        })
        .to_string(),
    )
    .unwrap();
    vm::ensure_images_from_cache(
        &environment,
        &directory,
        &mut ProgressReporter::new(ProgressMode::Off, None, &[]),
        |_, _| panic!("pulled upstream image must not trigger pull, bake, or seal"),
    )
    .unwrap();
    fs::remove_dir_all(directory).unwrap();
}

#[test]
fn forced_network_reconcile_never_mutates_another_project_with_same_name() {
    let environment = scoped_network_environment();
    let (result, requests) = network_rpc_requests(
        json!({
            "networks":[{"name":"lan","id":"lan","project":"iq-store","stack":"iq-store:iq-store",
                "cidr":"10.92.0.0/24","mode":"shared","nat_egress":true,"backend":"vmnet"}],
            "attachments":[{"vm_id":"iq-store/docker","network":"lan","project":"iq-store","ip":"10.92.0.2"}]
        }),
        |path| force_networks(&environment, path),
    );
    result.unwrap();
    let methods: Vec<_> = requests
        .iter()
        .map(|r| r["method"].as_str().unwrap())
        .collect();
    assert_eq!(methods, ["net.list", "net.create"]);
    assert_eq!(requests[1]["params"]["project"], "kube-lab");
}

#[test]
fn network_overlap_gate_rejects_foreign_cidr_before_any_forced_mutation() {
    let environment = scoped_network_environment();
    let (result, requests) = network_rpc_requests(
        json!({
            "networks":[{"name":"lan","project":"other","cidr":"10.90.0.0/24"}]
        }),
        |path| force_networks(&environment, path),
    );
    assert!(result.unwrap_err().message.contains("overlaps"));
    assert_eq!(requests.len(), 1);
}

#[test]
fn purge_preserves_unconfirmed_vms_removed_from_the_config() {
    let environment = scoped_network_environment();
    drift::with_state_dir(|state| {
        let owned = |kind, id| {
            let mut item = resource(kind, id, "{}", "running");
            item.labels.extend([
                ("managed-by".into(), "vzctl".into()),
                ("project".into(), "kube-lab".into()),
                ("stack_id".into(), stack_id(&environment)),
            ]);
            item
        };
        let actual = [
            owned("vm", "kube-lab/retired"),
            owned("remote_vm", "kube-lab/moved"),
        ];
        let options = purge_options();
        let desired = desired_state(&options, Mode::Down, &actual, None).unwrap();
        let folder = state.join("vms/kube-lab/retired");
        let disk = folder.join("root.raw");
        fs::create_dir_all(&folder).unwrap();
        fs::write(&disk, b"still owned").unwrap();
        let check = |running: &[&str]| {
            let (result, calls) = network_rpc_requests(
                json!({"running":running,"networks":[],"attachments":[]}),
                |path| PurgePlan::read(&options, &desired, &actual, path)?.require(None),
            );
            assert_eq!(drift::methods(&calls), ["vm.list", "net.list", "port.list"]);
            result
        };
        let failure = check(&[]).unwrap_err();
        assert_eq!(failure.code, EXIT_INVALID_INPUT);
        assert!(failure.message.contains("kube-lab/retired"));
        assert_eq!(fs::read(&disk).unwrap(), b"still owned");
        fs::remove_dir_all(&folder).unwrap();
        assert!(check(&["kube-lab/retired"]).is_err());
        check(&["other/retired"]).unwrap();
    });
}

fn purge_options() -> Options {
    let mut options = parse("down", ["--purge".to_string()].into_iter()).unwrap();
    options.config = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/validate/valid-kubernetes.yaml");
    options
}

#[test]
fn network_down_and_forced_recreate_only_address_scoped_owner() {
    let environment = scoped_network_environment();
    let snapshot = json!({
        "networks":[
            {"id":"lan","name":"lan","project":"iq-store","stack":"iq-store:iq-store","cidr":"10.92.0.0/24"},
            {"id":"kube-lab/lan","name":"lan","project":"kube-lab","stack":"kube-lab:kube-lab","cidr":"10.89.0.0/24",
             "mode":"shared","nat_egress":true,"backend":"vmnet","labels":{"managed-by":"vzctl"}}],
        "attachments":[
            {"vm_id":"iq-store/docker","network":"lan","network_id":"lan","project":"iq-store","stack":"iq-store:iq-store","ip":"10.92.0.2"},
            {"vm_id":"kube-lab/kube-server","network":"lan","network_id":"kube-lab/lan",
             "project":"kube-lab","stack":"kube-lab:kube-lab","ip":"10.89.0.10"}]
    });
    let (result, requests) =
        network_rpc_requests(snapshot.clone(), |path| force_networks(&environment, path));
    result.unwrap();
    // Looks whether the VM runs, then changes only this project.
    assert_eq!(requests[1]["method"], "vm.list");
    let requests: Vec<_> = requests
        .iter()
        .filter(|r| r["method"] != "vm.list")
        .collect();
    assert_eq!(requests[1]["method"], "net.detach");
    assert_eq!(requests[1]["params"]["vm_id"], "kube-lab/kube-server");
    assert_eq!(requests[2]["method"], "net.delete");
    assert_eq!(requests[2]["params"]["name"], "kube-lab/lan");
    assert!(requests
        .iter()
        .skip(1)
        .all(|r| r["params"]["project"] == "kube-lab"));
    let (result, requests) = drift::with_state_dir(|_| {
        let options = purge_options();
        let desired = desired_state(&options, Mode::Down, &[], None).unwrap();
        network_rpc_requests(snapshot, |path| {
            let plan = PurgePlan::read(&options, &desired, &[], path)?;
            plan.require(None)?;
            plan.detach(&options, &environment, path)?;
            plan.destroy(&options, &environment, path)
        })
    });
    result.unwrap();
    let mutations: Vec<_> = requests
        .iter()
        .filter(|r| {
            r["method"] != "net.list" && r["method"] != "vm.list" && r["method"] != "port.list"
        })
        .collect();
    assert_eq!(mutations.len(), 2);
    assert_eq!(mutations[0]["params"]["vm_id"], "kube-lab/kube-server");
    assert_eq!(mutations[1]["params"]["name"], "kube-lab/lan");
    assert!(mutations
        .iter()
        .all(|r| r["params"]["project"] == "kube-lab"));
}

#[test]
fn force_recreate_rejects_every_foreign_attachment_before_first_mutation() {
    let environment = scoped_network_environment();
    for stack in [json!("other-stack"), Value::Null] {
        let snapshot = json!({
            "networks":[{"id":"kube-lab/lan","name":"lan","project":"kube-lab",
                "stack":"kube-lab:kube-lab","cidr":"10.89.0.0/24","mode":"shared"}],
            "attachments":[
                {"vm_id":"kube-lab/kube-server","network":"lan","network_id":"kube-lab/lan",
                 "project":"kube-lab","stack":"kube-lab:kube-lab","ip":"10.89.0.10"},
                {"vm_id":"kube-lab/manual","network":"lan","network_id":"kube-lab/lan",
                 "project":"kube-lab","stack":stack,"ip":"10.89.0.11"}]
        });
        let (result, requests) =
            network_rpc_requests(snapshot, |path| force_networks(&environment, path));
        assert!(result
            .unwrap_err()
            .message
            .contains("foreign or unowned attachments"));
        assert_eq!(
            requests.len(),
            1,
            "must not detach even the earlier owned attachment"
        );
    }
}

#[test]
fn edge_reconcile_rpc_uses_extended_timeout() {
    assert_eq!(edge_reconcile_rpc_timeout_secs("ingress.ensure"), Some(90));
    assert_eq!(rpc_timeout_secs("ingress.ensure", &json!({})), 90);
    assert_eq!(rpc_timeout_secs("vm.list", &json!({})), 10);
    // Supervisor start can spend 5s releasing the old helper and another 5s
    // confirming its successor. The transport deadline must leave headroom.
    assert_eq!(rpc_timeout_secs("vm.start", &json!({})), 20);
}

#[test]
fn rpc_transient_failure_matches_ingress_timeout_and_edge_errors() {
    use crate::supervisor_rpc::{RemoteError, RpcError};
    let remote = |message: &str| {
        RpcError::Remote(RemoteError {
            code: Some(-32000),
            message: Some(message.into()),
            data: None,
        })
    };
    // ingress.ensure read timeout: EAGAIN (os error 35) from SO_RCVTIMEO.
    assert!(RpcError::Read(std::io::Error::from_raw_os_error(35)).is_transient());
    assert!(remote("vz-edge did not respond").is_transient());
    assert!(remote("dns-bind connect: Connection refused").is_transient());
    assert!(!remote("invalid Caddyfile").is_transient());
}

#[test]
fn ca_is_ensured_before_vm_creation() {
    let ca = APPLY_STEPS
        .iter()
        .position(|step| *step == "ensure_ca")
        .unwrap();
    let vms = APPLY_STEPS
        .iter()
        .position(|step| *step == "ensure_vms")
        .unwrap();
    assert!(ca < vms);
}

#[test]
fn guest_utils_runs_after_agents_before_mounts() {
    let agents = APPLY_STEPS
        .iter()
        .position(|step| *step == "await_agents")
        .unwrap();
    let utils = APPLY_STEPS
        .iter()
        .position(|step| *step == "ensure_guest_utils")
        .unwrap();
    let cloud_init = APPLY_STEPS
        .iter()
        .position(|step| *step == "await_cloud_init")
        .unwrap();
    let mounts = APPLY_STEPS
        .iter()
        .position(|step| *step == "ensure_docker_project_mount")
        .unwrap();
    assert!(agents < cloud_init);
    assert!(cloud_init < utils);
    assert!(utils < mounts);
}

#[test]
fn cloud_init_json_tracks_stages_and_strict_failure_codes() {
    let running = parse_cloud_init_json(
        0,
        &json!({
            "status": "running",
            "extended_status": "running",
            "stage": "modules-config",
            "datasource": "nocloud",
            "errors": [],
            "recoverable_errors": {},
        }),
    );
    assert_eq!(running.state, CloudInitState::Running);
    assert_eq!(running.stage.as_deref(), Some("modules-config"));
    assert_eq!(running.datasource.as_deref(), Some("nocloud"));

    let done = parse_cloud_init_json(
        0,
        &json!({"status": "done", "errors": [], "recoverable_errors": {}}),
    );
    assert_eq!(done.state, CloudInitState::Done);

    let degraded = parse_cloud_init_json(
        2,
        &json!({"status": "done", "recoverable_errors": {"warning": ["x"]}}),
    );
    assert!(matches!(degraded.state, CloudInitState::Failed(_)));
}

#[test]
fn cloud_init_long_fallback_handles_running_disabled_and_failure() {
    let running = parse_cloud_init_long(
        0,
        "status: running\ndetail:\nRunning in stage: modules-final\n",
        "",
    );
    assert_eq!(running.state, CloudInitState::Running);
    assert_eq!(running.stage.as_deref(), Some("modules-final"));
    assert!(matches!(
        parse_cloud_init_long(0, "status: disabled", "").state,
        CloudInitState::Failed(_)
    ));
    assert!(matches!(
        parse_cloud_init_long(1, "status: error", "").state,
        CloudInitState::Failed(_)
    ));
}

#[test]
fn cloud_init_monitor_emits_all_four_stages_and_completion() {
    let stages = ["init-local", "init", "modules-config", "modules-final"];
    let mut observations = stages
        .iter()
        .map(|stage| CloudInitObservation {
            state: CloudInitState::Running,
            stage: Some((*stage).to_string()),
            datasource: Some("NoCloud".to_string()),
        })
        .chain(std::iter::once(CloudInitObservation {
            state: CloudInitState::Done,
            stage: None,
            datasource: None,
        }));
    let (tx, rx) = mpsc::channel();
    monitor_cloud_init_with(
        "demo/web",
        Duration::from_secs(1),
        Duration::ZERO,
        tx,
        || Ok(observations.next().expect("finite cloud-init sequence")),
    );
    let events = rx.into_iter().collect::<Vec<_>>();
    let reported = events
        .iter()
        .filter_map(|event| match event {
            CloudInitEvent::Update { stage, .. } => stage.as_deref(),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(reported, stages);
    assert!(matches!(events.last(), Some(CloudInitEvent::Done { .. })));
}

#[test]
fn cloud_init_monitors_multiple_vms_in_parallel() {
    let (tx, rx) = mpsc::channel();
    thread::scope(|scope| {
        for vm_id in ["demo/web", "demo/db"] {
            let tx = tx.clone();
            scope.spawn(move || {
                monitor_cloud_init_with(vm_id, Duration::from_secs(1), Duration::ZERO, tx, || {
                    Ok(CloudInitObservation {
                        state: CloudInitState::Done,
                        stage: None,
                        datasource: None,
                    })
                });
            });
        }
    });
    drop(tx);
    let completed = rx
        .into_iter()
        .filter_map(|event| match event {
            CloudInitEvent::Done { vm_id } => Some(vm_id),
            _ => None,
        })
        .collect::<BTreeSet<_>>();
    assert_eq!(
        completed,
        BTreeSet::from(["demo/db".into(), "demo/web".into()])
    );
}

#[test]
fn cloud_init_monitor_reports_timeout_and_missing_command() {
    let (tx, rx) = mpsc::channel();
    monitor_cloud_init_with("demo/web", Duration::ZERO, Duration::ZERO, tx, || {
        Err(Failure::new(EXIT_OPERATION, "agent antwortet nicht"))
    });
    let event = rx.recv().unwrap();
    assert!(matches!(
        event,
        CloudInitEvent::Failed { message, .. }
            if message.contains("Timeout") && message.contains("agent antwortet nicht")
    ));
    assert!(cloud_init_command_missing(127, ""));
    assert!(cloud_init_command_missing(
        1,
        "cloud-init: command not found"
    ));
    assert!(cloud_init_command_missing(1, "No such file or directory"));
    assert!(!cloud_init_command_missing(1, "status: error"));
}

#[test]
fn cloud_init_diagnostics_redact_sensitive_values() {
    assert_eq!(
        safe_status_text("authorization token=top-secret"),
        "[sensible Diagnose ausgeblendet]"
    );
    assert_eq!(safe_status_text("DataSourceNoCloud"), "DataSourceNoCloud");
}

#[test]
fn failed_helper_diagnostics_include_vm_and_safe_error() {
    let wanted = BTreeSet::from(["monitos/monitos-main".to_string()]);
    let diagnostics = failed_helper_diagnostics(
        &json!([{
            "vm_id": "monitos/monitos-main",
            "state": "failed",
            "last_error": "console socket path is too long",
        }]),
        &wanted,
    );

    assert_eq!(
        diagnostics,
        vec!["monitos/monitos-main: console socket path is too long"]
    );
}

#[test]
fn progress_defaults_preserve_json_and_down_contracts() {
    let json = parse(
        "apply",
        ["--format", "json"].into_iter().map(str::to_string),
    )
    .unwrap();
    assert_eq!(json.progress, ProgressMode::Off);

    let down = parse("down", std::iter::empty()).unwrap();
    assert_eq!(down.progress, ProgressMode::Plain);

    let explicit = parse(
        "apply",
        ["--format", "json", "--progress", "plain"]
            .into_iter()
            .map(str::to_string),
    )
    .unwrap();
    assert_eq!(explicit.progress, ProgressMode::Plain);

    let missing = parse("apply", ["--progress"].into_iter().map(str::to_string)).unwrap_err();
    assert_eq!(missing.code, EXIT_USAGE);
    assert!(missing.message.contains("requires plain, ui, or off"));
}

#[test]
fn ca_rollout_uses_primary_agent_method_without_fallback() {
    let targets = vec!["demo/web".to_string()];
    let fingerprint = "a".repeat(64);
    let mut methods = Vec::new();
    rollout_ca_to_vms(&targets, "pem", &fingerprint, |method, _| {
        methods.push(method.to_string());
        Ok(json!({"installed": true, "fingerprint": fingerprint}))
    })
    .unwrap();
    assert_eq!(methods, vec!["vm.exec", "vm.agent.ca_inject"]);
}

#[test]
fn ca_rollout_skips_vms_that_already_trust_the_ca() {
    let targets = vec!["demo/web".to_string()];
    let mut methods = Vec::new();
    rollout_ca_to_vms(&targets, "pem", &"c".repeat(64), |method, _| {
        methods.push(method.to_string());
        Ok(json!({"exit": 0, "stdout": "present\n"}))
    })
    .unwrap();
    assert_eq!(methods, vec!["vm.exec"]);
}

#[test]
fn ca_rollout_stops_before_writing_when_the_guest_is_full() {
    let targets = vec!["neti/main-node".to_string()];
    let mut methods = Vec::new();
    let failure = rollout_ca_to_vms(&targets, "pem", &"d".repeat(64), |method, _| {
        methods.push(method.to_string());
        Ok(json!({"exit": 0, "stdout": "space / 12 900\nspace /var/lib/vzctl 12 900\n"}))
    })
    .unwrap_err();
    assert_eq!(methods, vec!["vm.exec"]);
    assert!(failure.message.contains("neti/main-node: not enough space"));
    assert!(failure.message.contains("/: 12 KiB free, 4096 KiB needed"));
}

#[test]
fn ca_preflight_reads_space_inodes_and_unknown_values() {
    assert_eq!(evaluate_ca_preflight("present\n"), CaPreflight::Present);
    assert_eq!(
        evaluate_ca_preflight("space / 8000000 500000\nspace /var/lib/vzctl - -\n"),
        CaPreflight::Ready
    );
    assert_eq!(
        evaluate_ca_preflight("space / 8000000 3\n"),
        CaPreflight::Short("/: 3 inodes free, 64 needed".into())
    );
    assert_eq!(evaluate_ca_preflight(""), CaPreflight::Ready);
}

#[test]
fn ca_rollout_falls_back_and_aggregates_vm_failures() {
    let targets = vec!["demo/web".to_string(), "demo/db".to_string()];
    let fingerprint = "b".repeat(64);
    let mut calls = Vec::new();
    let failure = rollout_ca_to_vms(&targets, "pem", &fingerprint, |method, params| {
        let vm_id = params["vm_id"].as_str().unwrap().to_string();
        calls.push((vm_id.clone(), method.to_string()));
        if method == "vm.agent.ca_inject" {
            return Err(Failure::new(EXIT_OPERATION, "old agent"));
        }
        if vm_id == "demo/web" {
            Ok(json!({"exit": 1, "stderr": "update failed"}))
        } else {
            Ok(json!({"exit": 0, "stdout": "ok", "stderr": ""}))
        }
    })
    .unwrap_err();
    assert!(failure.message.contains("demo/web"));
    assert!(failure.message.contains("update failed"));
    assert!(!failure.message.contains("demo/db:"));
    // Per VM: preflight, ca_inject and the fallback.
    assert_eq!(calls.len(), 6);
}

fn resource(kind: &str, name: &str, spec: &str, state: &str) -> Resource {
    Resource {
        kind: kind.to_string(),
        name: name.to_string(),
        labels: BTreeMap::from([("spec".to_string(), spec.to_string())]),
        state: state.to_string(),
    }
}

#[test]
fn complete_config_and_referenced_files_change_resume_hash_and_plan() {
    let root = std::env::temp_dir().join(format!(
        "vz-inputs-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir_all(&root).unwrap();
    let fixture = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../examples/edge-dmz/hypernetwork.config.yaml");
    let mut environment = config::validate_path(&fixture).unwrap();
    let first_vm = environment.spec.vms.values_mut().next().unwrap();
    first_vm.cloud_init = Some("cloud.yaml".into());
    first_vm.compose_files = vec!["compose.yaml".into()];
    fs::write(root.join("cloud.yaml"), "old cloud data").unwrap();
    fs::write(
        root.join("compose.yaml"),
        "services:\n  web:\n    image: nginx\n    env_file: runtime.env\n",
    )
    .unwrap();
    fs::write(root.join("runtime.env"), "PASSWORD=secret-one").unwrap();
    let desired = |env: &Environment| {
        let mut resources = desired_resources(env).unwrap();
        append_input_resources(env, &root, &root.join("state"), &mut resources).unwrap();
        resources
    };
    let initial = desired(&environment);
    let hash = desired_hash(&environment, &initial).unwrap();
    assert!(!serde_json::to_string(&initial)
        .unwrap()
        .contains("secret-one"));
    fs::write(root.join("runtime.env"), "PASSWORD=secret-two").unwrap();
    let changed = desired(&environment);
    assert_ne!(hash, desired_hash(&environment, &changed).unwrap());
    let plan = build_plan(Mode::Apply, changed, initial.clone());
    assert!(plan
        .actions
        .iter()
        .any(|a| a.kind == "input" && a.action == "update"));

    let baseline = serde_json::to_value(&environment).unwrap();
    for (key, value) in [
        ("ports", json!(["65531:web:80"])),
        ("volumes", json!({"data": "/tmp"})),
        ("certs", json!({"enabled": false})),
        ("ingress", json!({"enabled": false, "routes": []})),
        (
            "oidc",
            json!({"enabled": false, "issuer": "https://auth.svc.demo.vz.test"}),
        ),
        (
            "observability",
            json!({"probes": [{"name": "web", "from": "host", "target": "https://web", "expect": "http2xx"}]}),
        ),
        (
            "resilience",
            json!({"network": {"restartVMsOnStuckEgress": true}}),
        ),
    ] {
        // Mutate serialized values from each fixture category, preserving its shape.
        let mut document = baseline.clone();
        document["spec"][key] = value;
        let updated = serde_json::from_value::<Environment>(document).unwrap();
        let resources = desired_resources(&updated).unwrap();
        let baseline_resources = desired_resources(&environment).unwrap();
        assert_ne!(
            desired_hash(&environment, &baseline_resources).unwrap(),
            desired_hash(&updated, &resources).unwrap(),
            "{key}"
        );
        let plan = build_plan(Mode::Apply, resources, baseline_resources);
        assert!(
            plan.actions
                .iter()
                .any(|a| a.kind == key.trim_end_matches('s') || a.kind == key),
            "{key}"
        );
    }
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn heartbeat_renews_during_work_and_reports_loss() {
    use std::os::unix::net::UnixListener;
    let path = std::env::temp_dir().join(format!("vz-heartbeat-{}.sock", std::process::id()));
    let _ = fs::remove_file(&path);
    let listener = UnixListener::bind(&path).unwrap();
    let server = thread::spawn(move || {
        for index in 0..3 {
            let (mut stream, _) = listener.accept().unwrap();
            let mut line = String::new();
            BufReader::new(stream.try_clone().unwrap())
                .read_line(&mut line)
                .unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(request["method"], "stack.heartbeat");
            assert_eq!(request["params"]["id"], "journal");
            if index == 2 {
                writeln!(
                    stream,
                    "{}",
                    json!({"error": {"code": 6, "message": "lease lost"}})
                )
                .unwrap();
            } else {
                writeln!(stream, "{}", json!({"result": {"renewed": true}})).unwrap();
            }
        }
    });
    let heartbeat =
        LeaseHeartbeat::start(&path, "journal", "stack", "owner", Duration::from_millis(5))
            .unwrap();
    server.join().unwrap();
    let failure = heartbeat.stop().unwrap_err();
    assert_eq!(failure.code, EXIT_LEASE_HELD);
    fs::remove_file(path).unwrap();
}

#[test]
fn desired_vm_resources_use_project_runtime_ids() {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../examples/edge-dmz/hypernetwork.config.yaml");
    let environment = config::validate_path(&path).expect("edge-dmz config");
    let desired = desired_resources(&environment).unwrap();
    let vm_names = desired
        .iter()
        .filter(|resource| resource.kind == "vm")
        .map(|resource| resource.name.as_str())
        .collect::<BTreeSet<_>>();
    assert!(vm_names.contains("edge-dmz/web"));
    assert!(vm_names.contains("edge-dmz/router"));
    assert!(!vm_names.contains("web"));
    assert!(!vm_names.contains("router"));
}

#[test]
fn idempotent_plan_has_no_actions() {
    let desired = vec![resource("network", "lan", "{}", "active")];
    let plan = build_plan(Mode::Apply, desired.clone(), desired);
    assert!(plan.actions.is_empty());
}

#[test]
fn up_only_creates_and_starts() {
    let desired = vec![resource("vm", "web", "{\"disk\":2}", "running")];
    let actual = vec![
        resource("vm", "web", "{\"disk\":1}", "stopped"),
        resource("network", "old", "{}", "active"),
    ];
    let plan = build_plan(Mode::Up, desired, actual);
    assert_eq!(plan.actions.len(), 1);
    assert_eq!(plan.actions[0].action, "start");
}

#[test]
fn apply_marks_vm_and_network_updates_breaking() {
    let desired = vec![resource("vm", "web", "{\"disk\":2}", "running")];
    let actual = vec![resource("vm", "web", "{\"disk\":1}", "running")];
    let plan = build_plan(Mode::Apply, desired, actual);
    assert!(plan.actions[0].breaking);
}

#[test]
fn parses_gib_and_tib() {
    for text in ["4G", "4Gi", "4GB", "4GiB", "4gib"] {
        assert_eq!(disk_gib(text).unwrap(), 4, "{text}");
    }
    for text in ["2T", "2Ti", "2TB", "2TiB", "2tib"] {
        assert_eq!(disk_gib(text).unwrap(), 2048, "{text}");
    }
    for invalid in ["0G", "512M", "4", "8589934592G", "18446744073709551615T"] {
        assert!(disk_gib(invalid).is_err(), "{invalid}");
    }
}

#[test]
fn retry_requires_all_vmnet_nics_but_keeps_automatic_and_logical_networks() {
    let mut environment = config::validate_source(include_str!(
        "../../tests/fixtures/validate/valid-full.yaml"
    ))
    .unwrap();
    let bundle = tempfile::tempdir().unwrap();
    let mut vm = environment.spec.vms["router"].clone();
    let write = |nics: Value| {
        fs::write(
            bundle.path().join("vm.json"),
            json!({
                "managed-by": "vzctl", "roles": ["router"],
                "disks": {"root": {"size_gib": 4}}, "identity": {"nics": nics}
            })
            .to_string(),
        )
        .unwrap();
    };
    let matches =
        |env: &Environment, vm: &VmConfig| bundle_matches_vm(bundle.path(), env, vm).unwrap();
    write(json!([{"network":"dmz","address":"10.80.0.2"}]));
    assert!(!matches(&environment, &vm), "missing second NIC");
    write(json!([{"network":"lan","address":"10.90.0.2"},{"network":"dmz","address":"10.80.0.2"}]));
    assert!(matches(&environment, &vm));
    environment.spec.networks.get_mut("lan").unwrap().backend = config::NetworkBackend::Docker;
    write(json!([{"network":"dmz","address":"10.80.0.2"}]));
    assert!(matches(&environment, &vm), "docker0 has no vmnet NIC");
    write(json!([{"network":"wrong","address":"10.80.0.2"}]));
    assert!(!matches(&environment, &vm));
    vm.networks.clear();
    assert!(
        !matches(&environment, &vm),
        "explicit and automatic are distinct"
    );
    write(json!([{"network":"shared","automatic":true,"address":"10.30.0.10"}]));
    assert!(
        matches(&environment, &vm),
        "the assigned default address is not drift"
    );
}

#[test]
fn bundle_match_rejects_stale_root_capacity() {
    let environment = config::validate_source(include_str!(
        "../../tests/fixtures/validate/valid-full.yaml"
    ))
    .unwrap();
    let vm = &environment.spec.vms["web"];
    let bundle = std::env::temp_dir().join(format!(
        "vzctl-bundle-match-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir_all(&bundle).unwrap();
    fs::write(
        bundle.join("vm.json"),
        serde_json::to_vec(&json!({
            "disks": {"root": {"size_gib": 20}},
            "roles": [],
            "identity": {"nics": [{"address": "10.80.0.10"}]}
        }))
        .unwrap(),
    )
    .unwrap();

    assert!(!bundle_matches_vm(&bundle, &environment, vm).unwrap());
    fs::remove_dir_all(bundle).unwrap();
}

#[test]
fn resume_keeps_original_down_purge_context() {
    let state = json!({
        "journal": {
            "id": "j-7",
            "payload": r#"{"desired_hash":"abc","mode":"down","purge":true,"purge_plan":{"scope":"abc","targets":[]}}"#
        }
    });
    assert_eq!(journal_context(&state).unwrap(), (Mode::Down, true));
    let summary = journal_summary(&state, "abc");
    assert_eq!(summary["purge"], true);
    let hint = journal_hint(&summary).unwrap();
    assert!(hint.contains(RESUME_PURGE_WARNING));
    assert!(hint.contains("apply --resume --journal-id j-7"));
    assert!(hint.contains("apply --abort --journal-id j-7"));
    let unbound =
        json!({"journal":{"payload":r#"{"mode":"down","purge":true,"desired_hash":"abc"}"#}});
    assert_eq!(journal_summary(&unbound, "abc")["resumable"], false);
    let legacy = json!({"journal":{"payload":r#"{"mode":"down","desired_hash":"abc"}"#}});
    let summary = journal_summary(&legacy, "abc");
    assert!(summary["purge"].is_null());
    assert!(journal_hint(&summary).unwrap().contains("unknown purge"));
}

#[test]
fn plan_reports_whether_an_incomplete_journal_is_resumable() {
    let state = json!({"journal": {
        "id": "433a912c", "generation": 99, "step": "ensure_ca_rollout", "status": "failed",
        "error": "No space left on device", "updated_at": "2026-12-09T08:03:27Z",
        "payload": r#"{"desired_hash":"abc","mode":"apply","purge":false}"#
    }});
    let same = journal_summary(&state, "abc");
    assert_eq!(same["resumable"], true);
    assert_eq!(same["mode"], "apply");
    assert_eq!(same["purge"], false);
    assert!(journal_hint(&same).unwrap().contains("apply --resume"));

    let changed = journal_summary(&state, "def");
    assert_eq!(changed["resumable"], false);
    let hint = journal_hint(&changed).unwrap();
    assert!(hint.contains("433a912c at ensure_ca_rollout (failed): No space left"));
    assert!(hint.contains("resume is not possible"));
    assert!(hint.contains("apply --abort --journal-id 433a912c"));
    assert!(!hint.contains("--resume"));
    let unsafe_id = json!({"id":"bad;id", "resumable":true});
    assert!(!journal_hint(&unsafe_id).unwrap().contains("vzctl apply"));

    assert!(journal_summary(&json!({"journal": null}), "abc").is_null());
    assert!(journal_hint(&json!({"id": "x", "status": "done"})).is_none());
}

#[test]
fn journal_id_requires_a_single_valid_recovery_target() {
    let apply = |args: &[&str]| parse("apply", args.iter().map(|arg| arg.to_string()));
    for args in [
        &["--journal-id", "j1"][..],
        &["--abort", "--journal-id"],
        &["--resume", "--journal-id", ""],
        &["--abort", "--journal-id", "  "],
        &["--resume", "--journal-id", "--force"],
        &["--resume", "--journal-id", "j1", "--journal-id", "j2"],
    ] {
        assert_eq!(apply(args).unwrap_err().code, EXIT_USAGE, "{args:?}");
    }
    let pinned = apply(&["--journal-id", "j1", "--resume", "--force"]).unwrap();
    assert_eq!(pinned.journal_id.as_deref(), Some("j1"));
    let legacy = apply(&["--abort"]).unwrap();
    assert!(legacy.journal_id.is_none());
}

#[test]
fn abort_reason_needs_abort() {
    let args = |list: &[&str]| list.iter().map(|arg| arg.to_string()).collect::<Vec<_>>();
    let options = parse(
        "apply",
        args(&["--abort", "--reason", "superseded"]).into_iter(),
    )
    .unwrap();
    assert_eq!(options.abort_reason.as_deref(), Some("superseded"));
    let failure = parse("apply", args(&["--reason", "x"]).into_iter()).unwrap_err();
    assert_eq!(failure.code, EXIT_USAGE);
}

#[test]
fn stale_helper_lock_is_safe_when_flock_free() {
    let path = std::env::temp_dir().join(format!(
        "vzctl-adopt-lock-{}-{}.lock",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::write(&path, "999999").unwrap();
    assert!(is_safe_stale_helper_lock(&path));
    fs::remove_file(&path).unwrap();
}

#[test]
fn kubernetes_removal_never_plans_implicit_cluster_prune() {
    let plan = build_plan(
        Mode::Apply,
        vec![],
        vec![resource("kubernetes", "dev", "{}", "ready")],
    );
    assert_eq!(plan.actions[0].action, "retain");
    assert!(!plan.actions[0].breaking);
}

#[test]
fn kubernetes_manifests_change_resume_hash_and_input_diff() {
    let root = std::env::temp_dir().join(format!(
        "vz-k-input-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir_all(&root).unwrap();
    let source = include_str!("../../tests/fixtures/validate/valid-kubernetes.yaml")
        .replace("kubernetes/workloads.yaml", "app.yaml");
    fs::write(root.join("hypernetwork.config.yaml"), source).unwrap();
    fs::write(
        root.join("app.yaml"),
        "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: x}\ndata: {x: one}\n",
    )
    .unwrap();
    let environment = load_config(&root).unwrap();
    let mut before = desired_resources(&environment).unwrap();
    append_input_resources(&environment, &root, &root, &mut before).unwrap();
    fs::write(
        root.join("app.yaml"),
        "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: x}\ndata: {x: two}\n",
    )
    .unwrap();
    let mut after = desired_resources(&environment).unwrap();
    append_input_resources(&environment, &root, &root, &mut after).unwrap();
    assert_ne!(
        desired_hash(&environment, &before).unwrap(),
        desired_hash(&environment, &after).unwrap()
    );
    assert!(build_plan(Mode::Diff, after, before)
        .actions
        .iter()
        .any(|a| a.kind == "input" && a.action == "update"));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn claims_follow_kubernetes_and_precede_consumer_start() {
    let index = |step| APPLY_STEPS.iter().position(|s| *s == step).unwrap();
    assert!(index("ensure_ingress") < index("ensure_service_claims"));
    assert!(index("apply_routes_policies") < index("ensure_kubernetes"));
    assert!(index("ensure_kubernetes") < index("ensure_service_claims"));
    assert!(index("ensure_service_claims") < index("ensure_containers"));
}

#[test]
fn degraded_claims_fail_apply_without_exposing_binding_values() {
    assert!(
        services::check_claim_readiness(&json!({"claims":[{"name":"db","state":"Ready"}]})).is_ok()
    );
    assert!(services::check_claim_readiness(&json!({})).is_err());
    assert!(services::check_claim_readiness(&json!({"claims":[{"state":"Retained"}]})).is_ok());
    assert!(
        services::check_claim_readiness(&json!({"claims":[],"warnings":["DiscoveryFailed"]}))
            .is_err()
    );
    let failure = services::check_claim_readiness(&json!({"claims":[{"name":"db","state":"Conflict","conditions":[{"type":"Ready","status":"False","reason":"OwnershipConflict","message":"private message"}],"secrets":{"password":"topsecret"}}]})).unwrap_err();
    assert_eq!(failure.code, EXIT_OPERATION);
    assert!(failure.message.contains("OwnershipConflict"));
    assert!(!failure.message.contains("private message"));
    assert!(!failure.message.contains("topsecret"));
}

#[test]
fn binding_mount_changes_are_planned_as_container_recreation() {
    let resource = |claims| Resource {
        kind: "container_binding".into(),
        name: "docker/api".into(),
        state: "mounted".into(),
        labels: BTreeMap::from([("spec".into(), claims)]),
    };
    let old = resource("[db]".into());
    let new = resource("[db,bucket]".into());
    let plan = build_plan(Mode::Apply, vec![new], vec![old.clone()]);
    assert_eq!(plan.actions[0].action, "recreate");
    assert!(plan.actions[0].reason.contains("binding mounts changed"));
    let removed = build_plan(Mode::Apply, vec![], vec![old]);
    assert_eq!(removed.actions[0].action, "recreate");
    assert!(removed.actions[0].reason.contains("removed"));
}

#[test]
fn down_disables_controllers_before_any_resource_mutation() {
    assert_eq!(DOWN_STEPS.first(), Some(&"disable_service_controllers"));
}

#[test]
fn revoked_edge_guard_prevents_initial_mutations() {
    let environment: Environment = serde_yaml::from_str(include_str!(
        "../../tests/fixtures/validate/valid-kubernetes.yaml"
    ))
    .unwrap();
    let result = reconcile_claim_edge(
        &environment,
        Path::new("/nonexistent"),
        Path::new("/nonexistent"),
        crate::controllers::ServiceKind::Ingress,
        &|| Err("RegistrationRevoked".into()),
    );
    assert_eq!(result.unwrap_err(), "RegistrationRevoked");
}

#[test]
fn transient_edge_retry_rechecks_registration_before_next_rpc() {
    use std::os::unix::net::UnixListener;
    let path = PathBuf::from(format!("/tmp/vz-guard-{}.sock", std::process::id()));
    let listener = UnixListener::bind(&path).unwrap();
    let server = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut line = String::new();
        BufReader::new(&stream).read_line(&mut line).unwrap();
        let request: Value = serde_json::from_str(&line).unwrap();
        writeln!(stream,"{}",json!({"jsonrpc":"2.0","id":request["id"],"error":{"code":-32000,"message":"vz-edge unavailable"}})).unwrap();
    });
    let checks = std::cell::Cell::new(0);
    let result = rpc_retrying(&path, "ingress.ensure", json!({}), &|| {
        checks.set(checks.get() + 1);
        if checks.get() > 1 {
            Err(Failure::new(EXIT_OPERATION, "RegistrationRevoked"))
        } else {
            Ok(())
        }
    });
    assert_eq!(result.unwrap_err().message, "RegistrationRevoked");
    assert_eq!(checks.get(), 2);
    server.join().unwrap();
    fs::remove_file(path).unwrap();
}

#[test]
fn resume_starts_at_journal_step_and_skips_earlier_ones() {
    assert_eq!(
        resume_start_index(APPLY_STEPS, Mode::Apply, Some("ensure_vms")).unwrap(),
        APPLY_STEPS
            .iter()
            .position(|step| *step == "ensure_vms")
            .unwrap()
    );
    assert_eq!(
        resume_start_index(DOWN_STEPS, Mode::Down, Some("stop_helpers")).unwrap(),
        DOWN_STEPS
            .iter()
            .position(|step| *step == "stop_helpers")
            .unwrap()
    );
}

#[test]
fn resume_from_initial_journal_step_runs_everything() {
    // The supervisor creates every journal at "validate", which is not a down step.
    assert_eq!(
        resume_start_index(APPLY_STEPS, Mode::Apply, Some("validate")).unwrap(),
        0
    );
    assert_eq!(
        resume_start_index(DOWN_STEPS, Mode::Down, Some("validate")).unwrap(),
        0
    );
    assert_eq!(resume_start_index(DOWN_STEPS, Mode::Down, None).unwrap(), 0);
}

#[test]
fn resume_with_unknown_step_is_rejected_not_skipped() {
    for (steps, mode, step) in [
        (APPLY_STEPS, Mode::Apply, "ensure_teleporter"),
        // An apply step in a down journal must not mark every down step done.
        (DOWN_STEPS, Mode::Down, "ensure_vms"),
    ] {
        let failure = resume_start_index(steps, mode, Some(step)).unwrap_err();
        assert_eq!(failure.code, EXIT_INCOMPLETE_JOURNAL);
        assert!(failure.message.contains(step), "{}", failure.message);
        assert!(failure.message.contains("--abort"), "{}", failure.message);
    }
}

#[test]
fn progress_steps_follow_the_mode_that_runs() {
    assert_eq!(steps_for(Mode::Down), DOWN_STEPS);
    assert_eq!(steps_for(Mode::Apply), APPLY_STEPS);
    assert_eq!(steps_for(Mode::Up), APPLY_STEPS);
}
