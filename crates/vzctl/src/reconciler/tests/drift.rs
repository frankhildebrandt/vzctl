//! What a run applies, withdraws and records when the config moved on.
use super::*;

fn action(action: &'static str, kind: &str, name: &str, breaking: bool) -> Plan {
    Plan {
        actions: vec![PlanAction {
            action,
            kind: kind.into(),
            name: name.into(),
            breaking,
            reason: "fixture".into(),
        }],
        desired: vec![],
    }
}

fn methods(requests: &[Value]) -> Vec<&str> {
    requests
        .iter()
        .filter_map(|request| request["method"].as_str())
        .collect()
}

/// Runs `work` with `VZCTL_STATE_DIR` pointing at a fresh directory.
fn with_state_dir<T>(work: impl FnOnce(&Path) -> T) -> T {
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
                execute_step(&step, &options, &environment, plan, socket, &mut progress)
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
