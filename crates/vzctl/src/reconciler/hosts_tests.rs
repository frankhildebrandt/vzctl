//! VMs that change their Mac must never lose data unattended.
use super::*;

const STACK: &str = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: shop }
spec:
  project: shop
  domain: shop.vz.test
  hosts: [macbook, studio]
  dns: { enabled: true, hostResolver: false, hostListen: "127.0.0.1:15353", forward: { enabled: true, upstream: system } }
  images: { base: { from: ubuntu-latest, role: base } }
  networks:
    lan: { cidr: 10.90.0.0/24, mode: shared, span: cluster }
    containers: { cidr: 10.95.0.0/24, mode: shared, natEgress: false, backend: docker }
  routes: []
  policies: []
  vms:
    web: { host: macbook, from: base, disk: 4G, dependsOn: [db], networks: [{ name: lan, ip: 10.90.0.10 }] }
    db:
      host: macbook
      from: base
      disk: 8G
      roles: [docker, router]
      networks: [{ name: lan, ip: 10.90.0.20 }, { name: containers, ip: 10.95.0.2 }]
      containers: { pg: { image: "postgres:17" } }
"#;

/// A Mac with its own state directory, for the span of one test.
struct Mac {
    state: tempfile::TempDir,
    previous: [(&'static str, Option<std::ffi::OsString>); 3],
    _guard: std::sync::MutexGuard<'static, ()>,
}

impl Mac {
    fn named(name: &str) -> Self {
        let guard = crate::test_env::lock();
        let mac = Self {
            state: tempfile::tempdir().unwrap(),
            previous: ["VZCTL_STATE_DIR", "VZCTL_IMAGES_DIR", "VZCTL_IWATCH_BIN"]
                .map(|key| (key, std::env::var_os(key))),
            _guard: guard,
        };
        std::env::set_var("VZCTL_STATE_DIR", mac.state.path());
        std::env::set_var("VZCTL_IMAGES_DIR", mac.state.path().join("images"));
        std::env::set_var("VZCTL_IWATCH_BIN", mac.state.path().join("iwatch"));
        mac.rename(name);
        mac
    }

    fn rename(&self, name: &str) {
        let identity = json!({ "name": name }).to_string();
        fs::write(self.state.path().join("cluster.json"), identity).unwrap();
    }

    fn pulled_image(&self) {
        let images = self.state.path().join("images");
        fs::create_dir_all(images.join("objects")).unwrap();
        fs::create_dir_all(images.join("aliases")).unwrap();
        let digest = "a".repeat(64);
        let object = format!("objects/{digest}.raw");
        fs::write(images.join(&object), b"base").unwrap();
        let alias = json!({
            "apiVersion": "vzctl.dev/image-alias/v1",
            "canonical_alias": "ubuntu-24.04",
            "image": {"path": object, "format": "raw", "sha256": digest},
        });
        fs::write(images.join("aliases/ubuntu-latest.json"), alias.to_string()).unwrap();
    }

    fn desired(&self, source: &str, mode: Mode, actual: &[Resource]) -> Result<Desired, Failure> {
        let config = self.state.path().join("hypernetwork.config.yaml");
        fs::write(&config, source).unwrap();
        desired_state(&options(mode, config), mode, actual, None)
    }

    fn bundle(&self, vm: &str, disk_gib: u64, ip: &str) -> PathBuf {
        let bundle = self.state.path().join("vms/shop").join(vm);
        fs::create_dir_all(&bundle).unwrap();
        let manifest = json!({
            "managed-by": "vzctl",
            "roles": ["docker", "router"],
            "disks": { "root": { "size_gib": disk_gib } },
            "identity": { "nics": [{ "address": ip }] },
        });
        fs::write(bundle.join("vm.json"), manifest.to_string()).unwrap();
        fs::write(bundle.join("root.raw"), "precious").unwrap();
        bundle
    }
}

impl Drop for Mac {
    fn drop(&mut self) {
        for (key, value) in &self.previous {
            match value {
                Some(path) => std::env::set_var(key, path),
                None => std::env::remove_var(key),
            }
        }
    }
}

fn options(mode: Mode, config: PathBuf) -> Options {
    Options {
        mode,
        config,
        format: Format::Json,
        locked: false,
        force: true,
        resume: false,
        abort: false,
        journal_id: None,
        abort_reason: None,
        purge: false,
        dry_run: false,
        plan_id: None,
        progress: ProgressMode::Off,
    }
}

fn moved(vm: &str) -> String {
    let from = match vm {
        "db" => "    db:\n      host: macbook",
        _ => panic!("unknown VM"),
    };
    assert_eq!(STACK.matches(from).count(), 1);
    STACK.replace(from, "    db:\n      host: studio")
}

fn vm_actions(plan: &Plan) -> Vec<(&'static str, &str, bool)> {
    plan.actions
        .iter()
        .filter(|action| action.kind == "vm")
        .map(|action| (action.action, action.name.as_str(), action.breaking))
        .collect()
}

/// The apply steps that touch VMs and their disks, in their real order. Both
/// VMs start out running and attached to `lan`.
fn converge_vms(
    environment: &Environment,
    plan: &Plan,
    config: &Path,
) -> (Result<(), Failure>, Vec<String>) {
    converge_vms_with(
        options(Mode::Apply, config.to_path_buf()),
        environment,
        plan,
        true,
    )
}

fn converge_vms_with(
    options: Options,
    environment: &Environment,
    plan: &Plan,
    include_vm_creation: bool,
) -> (Result<(), Failure>, Vec<String>) {
    let attachment = |vm: &str, network: &str, ip: &str| {
        json!({
            "vm_id": vm, "network": network, "ip": ip,
            "project": "shop", "stack": "shop:shop",
        })
    };
    let snapshot = json!({ "running": ["shop/web", "shop/db"], "networks": [{ "name": "lan", "project": "shop", "stack": "shop:shop", "cidr": "10.90.0.0/24", "mode": "shared" }, { "name": "containers", "project": "shop", "stack": "shop:shop", "cidr": "10.95.0.0/24", "mode": "shared", "nat_egress": false, "backend": "docker" }], "attachments": [
        attachment("shop/web", "lan", "10.90.0.10"),
        attachment("shop/db", "lan", "10.90.0.20"),
        attachment("shop/db", "containers", "10.95.0.2"),
    ]});
    let (result, calls) = tests::network_rpc_requests(snapshot, |socket| {
        let mut progress = ProgressReporter::new(ProgressMode::Off, None, &[]);
        APPLY_STEPS
            .iter()
            .filter(|step| {
                matches!(**step, "ensure_nets" | "attach_nets")
                    || (include_vm_creation && **step == "ensure_vms")
            })
            .try_for_each(|step| {
                execute_step(
                    step,
                    &options,
                    environment,
                    plan,
                    None,
                    socket,
                    &mut progress,
                )
            })
    });
    let calls = calls
        .iter()
        .map(|call| format!("{} {}", call["method"], call["params"]["vm_id"]).replace('"', ""))
        .collect();
    (result, calls)
}

#[test]
fn a_vm_that_moves_away_is_stopped_and_keeps_its_disk() {
    let mac = Mac::named("macbook");
    let before = mac.desired(STACK, Mode::Apply, &[]).unwrap().resources;
    for mode in [Mode::Apply, Mode::Up] {
        let after = mac.desired(&moved("db"), mode, &before).unwrap();
        let plan = build_plan(mode, after.resources, before.clone());
        // Only db moves; web depends on it and must not be recreated.
        assert_eq!(vm_actions(&plan), [("retain", "shop/db", true)]);
        assert!(plan
            .actions
            .iter()
            .all(|action| action.kind != REMOTE_VM_KIND && !is_workload(&action.kind)));

        let web = mac.bundle("web", 4, "10.90.0.10");
        let db = mac.bundle("db", 8, "10.90.0.20");
        let (result, calls) = converge_vms(&after.environment, &plan, mac.state.path());
        result.unwrap();
        // Stopped first: a running VM cannot be detached.
        assert_eq!(
            calls[..6],
            [
                "net.list null",
                "vm.stop shop/db",
                "vm.list null",
                "net.list null",
                "net.detach shop/db",
                "net.detach shop/db",
            ]
        );
        for bundle in [web, db] {
            assert_eq!(fs::read(bundle.join("root.raw")).unwrap(), b"precious");
        }
        // The next apply has nothing left to do and forgets nothing.
        let recorded = recorded_resources(mode, &plan.desired, before.clone());
        for next in [Mode::Apply, Mode::Up] {
            let again = mac.desired(&moved("db"), next, &recorded).unwrap();
            let actions = build_plan(next, again.resources, recorded.clone()).actions;
            // `up` deletes no networks; only that is left for `apply`.
            let left = (mode == Mode::Up && next == Mode::Apply) as usize;
            assert_eq!(actions.len(), left, "{actions:?}");
            assert!(actions.iter().all(|action| action.kind == "network"));
        }
    }
}

#[test]
fn a_vm_that_moves_here_needs_confirmation() {
    let mac = Mac::named("studio");
    let before = mac.desired(STACK, Mode::Apply, &[]).unwrap().resources;
    assert!(before.iter().all(|resource| resource.kind != "vm"));
    let after = mac.desired(&moved("db"), Mode::Apply, &before).unwrap();
    let plan = build_plan(Mode::Apply, after.resources, before.clone());
    assert_eq!(vm_actions(&plan), [("create", "shop/db", true)]);
    // Once here, it stays without another question.
    for mode in [Mode::Apply, Mode::Up] {
        let recorded = recorded_resources(mode, &plan.desired, before.clone());
        let again = mac.desired(&moved("db"), mode, &recorded).unwrap();
        assert!(build_plan(mode, again.resources, recorded)
            .actions
            .is_empty());
    }
}

#[test]
fn a_kept_disk_is_reused_only_if_it_fits() {
    let mac = Mac::named("macbook");
    let home = mac.desired(STACK, Mode::Apply, &[]).unwrap().resources;
    let away = mac.desired(&moved("db"), Mode::Apply, &home).unwrap();
    let leaving = build_plan(Mode::Apply, away.resources, home);
    mac.bundle("web", 4, "10.90.0.10");
    let bundle = mac.bundle("db", 8, "10.90.0.20");
    converge_vms(&away.environment, &leaving, mac.state.path())
        .0
        .unwrap();

    let resized = STACK.replace("disk: 8G", "disk: 16G");
    let wanted = mac
        .desired(&resized, Mode::Apply, &leaving.desired)
        .unwrap();
    let plan = build_plan(Mode::Apply, wanted.resources, leaving.desired.clone());
    let failure = converge_vms(&wanted.environment, &plan, mac.state.path())
        .0
        .unwrap_err();
    assert!(failure.message.contains("vm delete shop/db"), "{failure:?}");

    let wanted = mac.desired(STACK, Mode::Apply, &leaving.desired).unwrap();
    let plan = build_plan(Mode::Apply, wanted.resources, leaving.desired);
    for _ in 0..2 {
        // Also after an interrupted run.
        converge_vms(&wanted.environment, &plan, mac.state.path())
            .0
            .unwrap();
    }
    assert_eq!(fs::read(bundle.join("root.raw")).unwrap(), b"precious");
}

#[test]
fn a_returning_vm_takes_over_what_changed_meanwhile() {
    let mac = Mac::named("macbook");
    let bundle = mac.bundle("db", 8, "10.90.0.20");
    mac.bundle("web", 4, "10.90.0.10");
    let manifest = || crate::vm::read_manifest(&bundle).unwrap();
    let away = mac.desired(&moved("db"), Mode::Apply, &[]).unwrap();
    let bigger = STACK.replace("disk: 8G", "disk: 8G\n      cpus: 6");
    let wanted = mac.desired(&bigger, Mode::Up, &away.resources).unwrap();
    let plan = build_plan(Mode::Up, wanted.resources, away.resources);
    let come_back = || {
        fs::write(bundle.join("moved-away"), []).unwrap();
        converge_vms(&wanted.environment, &plan, mac.state.path()).0
    };
    // A disk of an older vzctl does not say what it was created from.
    come_back().unwrap();
    assert_eq!(manifest()["resources"]["cpus"], 6);

    // The image or cloud-init only counts at creation, so it must match.
    let vm = &wanted.environment.spec.vms["db"];
    let same = creation_fingerprint(vm, mac.state.path()).unwrap();
    record_creation("shop/db", &same).unwrap();
    come_back().unwrap();
    record_creation("shop/db", "another image").unwrap();
    let failure = come_back().unwrap_err();
    assert!(failure.message.contains("vm delete shop/db"), "{failure:?}");
    assert_eq!(fs::read(bundle.join("root.raw")).unwrap(), b"precious");
}

#[test]
fn a_vm_that_leaves_the_config_is_still_deleted() {
    let mac = Mac::named("macbook");
    let before = mac.desired(STACK, Mode::Apply, &[]).unwrap().resources;
    let start = STACK.find("    db:\n").unwrap();
    let mut without = STACK[..start].replace(", dependsOn: [db]", "");
    without = without.replace(
        "    containers: { cidr: 10.95.0.0/24, mode: shared, natEgress: false, backend: docker }\n",
        "",
    );
    let after = mac.desired(&without, Mode::Apply, &before).unwrap();
    let plan = build_plan(Mode::Apply, after.resources, before);
    assert!(vm_actions(&plan).contains(&("delete", "shop/db", true)));

    // On the other Mac the same change is nothing to confirm.
    mac.rename("studio");
    let before = mac.desired(STACK, Mode::Apply, &[]).unwrap().resources;
    let after = mac.desired(&without, Mode::Apply, &before).unwrap();
    let plan = build_plan(Mode::Apply, after.resources, before);
    let remote = plan
        .actions
        .iter()
        .find(|action| action.name == "shop/db")
        .unwrap();
    assert_eq!((remote.action, remote.breaking), ("delete", false));
}

#[test]
fn turning_a_single_mac_stack_into_a_shared_one_recreates_nothing() {
    let mac = Mac::named("macbook");
    let single = STACK
        .replace("  hosts: [macbook, studio]\n", "")
        .replace("host: macbook, ", "")
        .replace("      host: macbook\n", "")
        .replace(", span: cluster", "");
    let before = mac.desired(&single, Mode::Apply, &[]).unwrap();
    assert!(before.cluster.is_none());
    let after = mac
        .desired(STACK, Mode::Apply, &before.resources)
        .unwrap()
        .resources;
    let plan = build_plan(Mode::Apply, after, before.resources);
    assert!(plan.actions.is_empty(), "{:?}", plan.actions);
}

#[test]
fn a_mac_outside_the_stack_changes_nothing_but_can_take_it_down() {
    let mac = Mac::named("macbook");
    let running = mac.desired(STACK, Mode::Apply, &[]).unwrap().resources;
    mac.rename("mini");
    for mode in [Mode::Plan, Mode::Up, Mode::Apply] {
        assert!(mac.desired(STACK, mode, &running).is_err());
    }
    let down = mac.desired(STACK, Mode::Down, &running).unwrap();
    assert_eq!(down.environment.spec.vms.len(), 2);

    // A VM kept after a move is no longer part of what `down --purge` deletes.
    mac.rename("macbook");
    let away = mac.desired(&moved("db"), Mode::Apply, &running).unwrap();
    let down = mac
        .desired(&moved("db"), Mode::Down, &away.resources)
        .unwrap();
    let vms = down.environment.spec.vms.keys().collect::<Vec<_>>();
    assert_eq!(vms, ["web"]);
    // ... but one that still runs here is, although the config moved it.
    let down = mac.desired(&moved("db"), Mode::Down, &running).unwrap();
    assert_eq!(down.environment.spec.vms.len(), 2);
}

/// Position of the first such call; panics if it never happened.
fn first(calls: &[String], call: &str) -> usize {
    let position = calls.iter().position(|candidate| candidate == call);
    position.unwrap_or_else(|| panic!("no {call:?} in {calls:?}"))
}

#[test]
fn a_running_vm_is_stopped_before_its_network_changes() {
    let mac = Mac::named("macbook");
    mac.pulled_image();
    fs::write(mac.state.path().join("iwatch"), b"fixture").unwrap();
    let before = mac.desired(STACK, Mode::Apply, &[]).unwrap().resources;
    let without_web = STACK
        .lines()
        .filter(|line| !line.starts_with("    web:"))
        .collect::<Vec<_>>()
        .join("\n");
    let new_address = STACK.replace("ip: 10.90.0.10", "ip: 10.90.0.11");
    let recreated_network = STACK.replace(
        "mode: shared, span: cluster",
        "mode: shared, natEgress: false, span: cluster",
    );
    for (source, stopped, untouched) in [
        (&without_web, vec!["shop/web"], vec!["shop/db"]),
        (&new_address, vec!["shop/web"], vec!["shop/db"]),
        (&recreated_network, vec!["shop/web", "shop/db"], vec![]),
    ] {
        let web = mac.bundle("web", 4, "10.90.0.10");
        let db = mac.bundle("db", 8, "10.90.0.20");
        // Roles as in the config, so that only the change under test counts.
        let manifest = fs::read_to_string(web.join("vm.json")).unwrap();
        let manifest = manifest.replace(r#"["docker","router"]"#, "[]");
        fs::write(web.join("vm.json"), manifest).unwrap();
        let after = mac.desired(source, Mode::Apply, &before).unwrap();
        let plan = build_plan(Mode::Apply, after.resources, before.clone());
        let options = options(Mode::Apply, mac.state.path().to_path_buf());
        let (result, calls) = converge_vms_with(options, &after.environment, &plan, false);
        result.unwrap();
        for vm in stopped {
            let stop = first(&calls, &format!("vm.stop {vm}"));
            assert!(stop < first(&calls, &format!("net.detach {vm}")));
        }
        for vm in untouched {
            assert!(calls.iter().all(|call| !call.ends_with(vm)), "{calls:?}");
        }
        assert_eq!(fs::read(db.join("root.raw")).unwrap(), b"precious");
    }
}

#[test]
fn missing_agent_payload_keeps_the_upstream_vm_running_and_intact() {
    let mac = Mac::named("macbook");
    mac.pulled_image();
    let before = mac.desired(STACK, Mode::Apply, &[]).unwrap().resources;
    let source = STACK.replace("disk: 4G", "disk: 5G");
    let after = mac.desired(&source, Mode::Apply, &before).unwrap();
    let plan = build_plan(Mode::Apply, after.resources, before);
    let web = mac.bundle("web", 4, "10.90.0.10");
    mac.bundle("db", 8, "10.90.0.20");
    let manifest = fs::read(web.join("vm.json")).unwrap();
    let (result, calls) = tests::network_rpc_requests(json!({"running":["shop/web"]}), |socket| {
        ensure_vms_with(
            &after.environment,
            &plan,
            mac.state.path(),
            socket,
            &mut ProgressReporter::new(ProgressMode::Off, None, &[]),
            &mac.state.path().join("images"),
            |_, _| panic!("the configured VZCTL_IWATCH_BIN is missing"),
        )
    });
    let error = result.unwrap_err();
    assert!(
        error.message.contains("VZCTL_IWATCH_BIN"),
        "{}",
        error.message
    );
    assert!(calls.is_empty(), "{calls:?}");
    assert_eq!(fs::read(web.join("vm.json")).unwrap(), manifest);
    assert_eq!(fs::read(web.join("root.raw")).unwrap(), b"precious");
}

#[test]
fn invalid_cloud_init_is_rejected_before_network_recreation_or_ip_change() {
    let mac = Mac::named("macbook");
    let before = mac.desired(STACK, Mode::Apply, &[]).unwrap().resources;
    let web = mac.bundle("web", 4, "10.90.0.10");
    mac.bundle("db", 8, "10.90.0.20");
    fs::write(
        mac.state.path().join("seed.yaml"),
        "#cloud-config\npackages: [",
    )
    .unwrap();
    let source = STACK.replace("disk: 4G", "disk: 4G, cloudInit: seed.yaml");
    for recreate_network in [true, false] {
        let changed = if recreate_network {
            // Before ensure_images the new image may still need pulling.
            source.replace(
                "mode: shared, span: cluster",
                "mode: shared, natEgress: false, span: cluster",
            )
        } else {
            mac.pulled_image();
            source.replace("ip: 10.90.0.10", "ip: 10.90.0.11")
        };
        let after = mac.desired(&changed, Mode::Apply, &before).unwrap();
        let plan = build_plan(Mode::Apply, after.resources, before.clone());
        let options = options(Mode::Apply, mac.state.path().to_path_buf());
        let (result, calls) = converge_vms_with(options, &after.environment, &plan, false);
        let error = result.unwrap_err();
        assert!(
            error.message.contains("invalid cloud-init YAML"),
            "{}",
            error.message
        );
        assert_eq!(calls, ["net.list null"]);
        assert_eq!(fs::read(web.join("root.raw")).unwrap(), b"precious");
    }
}

#[test]
fn network_preflight_skips_an_already_replaced_vm_without_its_base() {
    let mac = Mac::named("macbook");
    let before = mac.desired(STACK, Mode::Apply, &[]).unwrap().resources;
    fs::write(mac.state.path().join("seed.yaml"), "#cloud-config\n").unwrap();
    let source = STACK.replace("disk: 8G", "disk: 8G\n      cloudInit: seed.yaml");
    let after = mac.desired(&source, Mode::Apply, &before).unwrap();
    let plan = build_plan(Mode::Apply, after.resources, before);
    assert_eq!(vm_actions(&plan), [("recreate", "shop/db", true)]);
    let db = mac.bundle("db", 8, "10.90.0.20");
    let vm = &after.environment.spec.vms["db"];
    record_creation(
        "shop/db",
        &creation_fingerprint(vm, mac.state.path()).unwrap(),
    )
    .unwrap();

    let options = options(Mode::Apply, mac.state.path().to_path_buf());
    let (result, calls) = converge_vms_with(options, &after.environment, &plan, false);
    result.unwrap();
    assert_eq!(calls, ["net.list null", "net.list null"]);
    assert_eq!(fs::read(db.join("root.raw")).unwrap(), b"precious");
}

#[test]
fn up_does_not_stop_a_running_vm_for_a_changed_address() {
    let mac = Mac::named("macbook");
    let before = mac.desired(STACK, Mode::Apply, &[]).unwrap().resources;
    let source = STACK.replace("ip: 10.90.0.10", "ip: 10.90.0.11");
    let after = mac.desired(&source, Mode::Up, &before).unwrap();
    let plan = build_plan(Mode::Up, after.resources, before);
    let options = options(Mode::Up, mac.state.path().to_path_buf());
    let (result, calls) = converge_vms_with(options, &after.environment, &plan, false);
    assert!(result.is_err());
    assert!(
        calls.iter().all(|call| !call.starts_with("vm.stop")),
        "{calls:?}"
    );
}
