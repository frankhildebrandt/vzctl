//! What a run applies, withdraws and records when the config moved on.
use super::*;

pub(super) fn action(action: &'static str, kind: &str, name: &str, breaking: bool) -> Plan {
    Plan {
        pins: None,
        actions: vec![PlanAction {
            action,
            kind: kind.into(),
            name: name.into(),
            breaking,
            reason: "fixture".into(),
        }],
        desired: vec![],
        actual: vec![],
    }
}

pub(super) fn methods(requests: &[Value]) -> Vec<&str> {
    requests
        .iter()
        .filter_map(|request| request["method"].as_str())
        .collect()
}

/// Runs `work` with `VZCTL_STATE_DIR` pointing at a fresh directory.
pub(super) fn with_state_dir<T>(work: impl FnOnce(&Path) -> T) -> T {
    let _env = crate::test_env::lock();
    let state = tempfile::tempdir().unwrap();
    let previous = std::env::var_os("VZCTL_STATE_DIR");
    std::env::set_var("VZCTL_STATE_DIR", state.path());
    let result = work(state.path());
    match previous {
        Some(path) => std::env::set_var("VZCTL_STATE_DIR", path),
        None => std::env::remove_var("VZCTL_STATE_DIR"),
    }
    result
}

fn live_lan(cidr: &str) -> Value {
    json!({
        "networks": [{"id":"kube-lab/lan","name":"lan","project":"kube-lab",
            "stack":"kube-lab:kube-lab","cidr":cidr,"mode":"shared","nat_egress":true,
            "backend":"vmnet","labels":{"managed-by":"vzctl"}}],
        "attachments": []
    })
}

#[test]
fn breaking_actions_need_force_or_a_yes() {
    let breaking = action("update", "vm", "lab/web", true).actions;
    assert!(authorize_breaking(false, &breaking, |_| Ok(true)).is_ok());
    let refused = authorize_breaking(false, &breaking, |_| Ok(false)).unwrap_err();
    assert_eq!(refused.code, EXIT_INVALID_INPUT);
    let never = |_: &[PlanAction]| -> Result<bool, Failure> { panic!("must not ask") };
    assert!(authorize_breaking(true, &breaking, never).is_ok());
    let routine = action("create", "vm", "lab/web", false).actions;
    assert!(authorize_breaking(false, &routine, never).is_ok());
}

#[test]
fn confirmed_network_change_recreates_without_force() {
    let environment = scoped_network_environment();
    let run = |plan: &Plan| {
        network_rpc_requests(live_lan("10.89.0.0/24"), |path| {
            let mut progress = ProgressReporter::new(ProgressMode::Off, None, &[]);
            ensure_networks(
                &environment,
                false,
                plan,
                Path::new("."),
                path,
                &mut progress,
            )
        })
    };
    let (result, calls) = run(&action("update", "network", "lan", true));
    result.unwrap();
    assert_eq!(methods(&calls), ["net.list", "net.delete", "net.create"]);

    let (result, calls) = run(&no_plan());
    assert!(result.unwrap_err().message.contains("--force"));
    assert_eq!(methods(&calls), ["net.list"]);
}

#[test]
fn host_mode_network_is_not_recreated_on_every_apply() {
    let mut environment = scoped_network_environment();
    environment.spec.networks.get_mut("lan").unwrap().mode = config::NetworkMode::Host;
    let (result, calls) = network_rpc_requests(live_lan("10.90.0.0/24"), |path| {
        force_networks(&environment, path)
    });
    result.unwrap();
    assert_eq!(methods(&calls), ["net.list"]);
}

#[test]
fn confirmed_cpu_and_memory_change_updates_the_kept_bundle() {
    let mut environment = scoped_network_environment();
    environment.spec.vms.retain(|name, _| name == "kube-server");
    let vm = environment.spec.vms.get_mut("kube-server").unwrap();
    vm.cpus = Some(6);
    vm.memory = None;
    let manifest = with_state_dir(|state| {
        let path = state.join("vms/kube-lab/kube-server/vm.json");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(
            &path,
            json!({
                "managed-by": "vzctl",
                "disks": {"root": {"size_gib": 20}},
                "roles": [],
                "identity": {"nics": [{"address": "10.90.0.10"}]},
                "resources": {"cpus": 2, "memory_mib": 2048},
            })
            .to_string(),
        )
        .unwrap();
        let (result, calls) = network_rpc_requests(json!({}), |socket| {
            let mut progress = ProgressReporter::new(ProgressMode::Off, None, &[]);
            let plan = action("update", "vm", "kube-lab/kube-server", true);
            ensure_vms(&environment, &plan, state, socket, &mut progress)
        });
        result.unwrap();
        assert!(calls.is_empty(), "the VM must keep running: {calls:?}");
        serde_json::from_slice::<Value>(&fs::read(path).unwrap()).unwrap()
    });
    assert_eq!(manifest["resources"]["cpus"], 6);
    assert_eq!(
        manifest["resources"]["memory_mib"],
        crate::DEFAULT_VM_MEMORY_MIB
    );
}

#[test]
fn dropping_a_referenced_file_is_not_breaking() {
    let gone = resource("input", "compose/app.yaml", "\"hash\"", "active");
    let plan = build_plan(Mode::Apply, vec![], vec![gone]);
    assert_eq!(plan.actions[0].action, "delete");
    assert!(!plan.actions[0].breaking);
}

#[test]
fn removing_the_last_policy_clears_the_router() {
    let mut environment = scoped_network_environment();
    let router = environment.spec.vms.get_mut("kube-server").unwrap();
    router.roles = vec!["router".into()];
    router.networks.push(router.networks[0].clone());
    let removed = action("delete", "policy", "lan-to-dmz", true);
    let (result, calls) = network_rpc_requests(json!({}), |socket| {
        apply_routes(&environment, &removed, socket)
    });
    result.unwrap();
    assert_eq!(methods(&calls), ["route.apply"]);
    assert_eq!(calls[0]["params"]["policies"], json!([]));

    let without_router = scoped_network_environment();
    for (environment, plan) in [(&environment, &no_plan()), (&without_router, &removed)] {
        let (result, calls) =
            network_rpc_requests(json!({}), |socket| apply_routes(environment, plan, socket));
        result.unwrap();
        assert!(calls.is_empty());
    }
}

#[test]
fn route_apply_outlasts_the_router_helper() {
    assert!(rpc_timeout_secs("route.apply", &json!({})) > 35);
}

#[test]
fn disabled_edge_sections_are_withdrawn_once() {
    let environment = scoped_network_environment();
    for section in ["ingress", "oidc"] {
        let withdraw = |plan: &Plan| {
            let (result, calls) = network_rpc_requests(json!({}), |socket| {
                let mut progress = ProgressReporter::new(ProgressMode::Off, None, &[]);
                let options =
                    parse("apply", ["--format", "json"].map(String::from).into_iter()).unwrap();
                let step = format!("ensure_{section}");
                execute_step(
                    &step,
                    &options,
                    &environment,
                    plan,
                    None,
                    socket,
                    &mut progress,
                )
            });
            result.unwrap();
            calls
        };
        let calls = withdraw(&action("delete", section, "default", true));
        assert_eq!(methods(&calls), [format!("{section}.purge")]);
        assert_eq!(calls[0]["params"]["project"], "kube-lab");
        assert!(withdraw(&no_plan()).is_empty());
    }
}

#[test]
fn up_and_down_keep_unapplied_drift_visible() {
    let old = resource("vm", "lab/web", r#"{"disk":"16G"}"#, "running");
    let gone = resource("vm", "lab/old", r#"{"disk":"8G"}"#, "running");
    let wanted = resource("vm", "lab/web", r#"{"disk":"32G"}"#, "running");
    let port = |spec| resource("port", "web", spec, "active");
    for mode in [Mode::Up, Mode::Down] {
        let recorded = recorded_resources(
            mode,
            &[wanted.clone(), port("\"8080:80\"")],
            vec![old.clone(), gone.clone(), port("\"8080:80\"")],
        );
        let next = build_plan(
            Mode::Apply,
            vec![wanted.clone(), port("\"8080:80\"")],
            recorded.clone(),
        );
        let planned = next
            .actions
            .iter()
            .map(|action| (action.action, action.name.as_str()))
            .collect::<Vec<_>>();
        assert_eq!(planned, [("delete", "lab/old"), ("update", "lab/web")]);
        let state = if mode == Mode::Down {
            "stopped"
        } else {
            "running"
        };
        assert_eq!(recorded[0].state, state);
    }
    let applied = recorded_resources(Mode::Apply, std::slice::from_ref(&wanted), vec![old, gone]);
    assert_eq!(applied, [wanted]);
}

#[test]
fn failed_oidc_env_write_fails_the_step() {
    let mut environment = scoped_network_environment();
    environment.spec.oidc = Some(
        serde_json::from_value(json!({
            "enabled": true,
            "mode": "oidc-simple",
            "issuer": "https://auth.svc.kube-lab.vz.test",
            "listen": "127.0.0.1:5556",
        }))
        .unwrap(),
    );
    let (result, calls) = with_state_dir(|state| {
        let clients = crate::oidc::clients_path(state, "kube-lab");
        fs::create_dir_all(clients.parent().unwrap()).unwrap();
        fs::write(
            clients,
            r#"{"clients":[{"id":"kube-server","secret":"s3cret"}]}"#,
        )
        .unwrap();
        network_rpc_requests(json!({}), |socket| ensure_oidc_inject(&environment, socket))
    });
    let failure = result.unwrap_err();
    assert!(
        failure.message.contains("kube-lab/kube-server"),
        "{}",
        failure.message
    );
    assert_eq!(calls[0]["params"]["cmd"][0], "sudo");
}

#[test]
fn retired_host_mode_blocks_new_runs_but_not_down() {
    let mut old = scoped_network_environment();
    old.spec.networks.get_mut("lan").unwrap().mode = config::NetworkMode::Host;
    for mode in [Mode::Plan, Mode::Diff, Mode::Up, Mode::Apply] {
        let refused = require_supported(&old, mode).unwrap_err();
        assert_eq!(refused.code, EXIT_INVALID_INPUT);
        let message = refused.message;
        assert!(message.contains("$.spec.networks.lan.mode"), "{message}");
        assert!(message.contains("natEgress: false"), "{message}");
    }
    require_supported(&old, Mode::Down).unwrap();

    let new = scoped_network_environment();
    require_supported(&new, Mode::Apply).unwrap();
    let plan = build_plan(
        Mode::Apply,
        desired_resources(&new).unwrap(),
        desired_resources(&old).unwrap(),
    );
    assert!(plan.actions.is_empty(), "{:?}", plan.actions);
}
