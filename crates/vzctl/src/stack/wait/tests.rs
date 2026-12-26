use super::*;
use crate::config::ProbeExpect;
use std::cell::Cell;

#[derive(Default)]
struct FakeClock {
    elapsed: Cell<Duration>,
    interrupted: Cell<bool>,
}

impl Clock for FakeClock {
    fn elapsed(&self) -> Duration {
        self.elapsed.get()
    }

    fn sleep(&self, duration: Duration) {
        self.elapsed.set(self.elapsed() + duration);
    }

    fn interrupted(&self) -> bool {
        self.interrupted.get()
    }
}

fn budget(ms: u64) -> Budget<FakeClock> {
    Budget {
        clock: FakeClock::default(),
        timeout: Duration::from_millis(ms),
    }
}

fn targets() -> Vec<Target> {
    let args = ["--probe", "api", "--claim", "app-db", "--probe", "api"].map(String::from);
    let options = parse(&args).unwrap();
    assert_eq!(options.timeout, Duration::from_secs(120));
    assert_eq!(options.targets.len(), 2);
    options.targets
}

#[test]
fn ready_must_coincide_in_one_round_even_if_a_previous_check_regresses() {
    let budget = budget(2000);
    let clock = &budget.clock;
    let mut targets = targets();
    let mut observations = [
        ("api", "Failed"),
        ("app-db", "Ready"),
        ("api", "Ready"),
        ("app-db", "Pending"),
        ("api", "Ready"),
        ("app-db", "Ready"),
    ]
    .into_iter();
    poll(
        &budget,
        &mut targets,
        || Ok(json!([])),
        |target, _| {
            let (name, state) = observations.next().unwrap();
            assert_eq!(target.name, name);
            clock.sleep(Duration::from_millis(10));
            Ok(Observation::new(state, "fixture"))
        },
    )
    .unwrap();
    assert!(observations.next().is_none());
    assert_eq!(targets[0].elapsed_ms, 1050);
    assert_eq!(targets[1].elapsed_ms, 1060);
    assert!(targets.iter().all(|target| target.checked_in_last_round));
}

#[test]
fn one_budget_includes_inventory_and_a_slow_final_success() {
    let budget = budget(1000);
    let clock = &budget.clock;
    let mut targets = targets();
    clock.sleep(Duration::from_millis(150)); // validation
    let failure = poll(
        &budget,
        &mut targets,
        || {
            clock.sleep(Duration::from_millis(200));
            Ok(json!([]))
        },
        |target, _| {
            if target.name == "api" {
                clock.sleep(Duration::from_millis(250));
            } else {
                assert_eq!(budget.remaining().unwrap(), Duration::from_millis(400));
                clock.sleep(Duration::from_millis(400));
            }
            Ok(Observation::new("Ready", "fixture"))
        },
    )
    .unwrap_err();
    assert_eq!(failure.code, EXIT_TIMEOUT);
    assert_eq!(clock.elapsed(), budget.timeout);
    assert_eq!(targets[0].elapsed_ms, 600);
    assert_eq!(targets[1].last.state, "Unknown");
    assert!(!targets[1].checked_in_last_round);
}

#[test]
fn delay_is_clamped_and_last_failure_survives_timeout() {
    let budget = budget(740);
    let mut targets = targets();
    let mut calls = 0;
    let failure = poll(
        &budget,
        &mut targets,
        || Ok(json!([])),
        |_, _| {
            calls += 1;
            budget.clock.sleep(Duration::from_millis(30));
            Ok(Observation::new("Failed", "Http503"))
        },
    )
    .unwrap_err();
    assert_eq!(failure.code, EXIT_TIMEOUT);
    assert_eq!(budget.clock.elapsed(), budget.timeout);
    assert_eq!(calls, 4);
    assert_eq!(targets[1].last.reason, "Http503");
    assert_eq!(targets[1].elapsed_ms, 620);
}

#[test]
fn interrupted_partial_round_keeps_last_completed_results_and_stops_work() {
    let budget = budget(5000);
    let mut targets = targets();
    let mut calls = 0;
    let failure = poll(
        &budget,
        &mut targets,
        || Ok(json!([])),
        |_, _| {
            calls += 1;
            if calls == 3 {
                budget.clock.interrupted.set(true);
            }
            Ok(if calls == 1 {
                Observation::new("Failed", "Http503")
            } else {
                Observation::new("Ready", "Reconciled")
            })
        },
    )
    .unwrap_err();
    assert_eq!(failure.code, EXIT_INTERRUPTED);
    assert_eq!(calls, 3);
    assert_eq!(targets[0].last.reason, "Http503");
    assert_eq!(targets[1].last.state, "Ready");
    assert!(targets.iter().all(|target| !target.checked_in_last_round));
}

#[test]
fn malformed_or_late_inventory_cannot_be_a_clean_stop_or_a_success() {
    for late in [false, true] {
        let budget = budget(1000);
        let failure = poll(
            &budget,
            &mut targets(),
            || {
                if late {
                    budget.clock.sleep(Duration::from_secs(2));
                }
                Ok(json!([{"vm_id": "lab/web"}]))
            },
            |_, _| panic!("inventory must fail first"),
        )
        .unwrap_err();
        assert_eq!(
            failure.code,
            if late { EXIT_TIMEOUT } else { EXIT_SUPERVISOR }
        );
    }
}

#[test]
fn claim_needs_an_unambiguous_ready_condition_and_only_reports_public_codes() {
    for record in [
        json!({}),
        json!({"state":"Retained"}),
        json!({"state":"Unknown","conditions":[{"type":"Ready","status":"True"}]}),
        json!({"state":"Ready"}),
        json!({"state":"Ready","conditions":[{"type":"Ready","status":"Unknown"}]}),
        json!({"state":"Ready","conditions":[{"type":"Ready","status":"True"},{"type":"Ready","status":"False"}]}),
    ] {
        assert_ne!(Observation::claim(&record).state, "Ready", "{record}");
    }
    let record = json!({"state":"Conflict","conditions":[{"type":"Ready","status":"False",
        "reason":"OwnershipConflict","message":"secret"}],"secrets":{"password":"secret"}});
    assert_eq!(
        json!(Observation::claim(&record)),
        json!({"state":"Conflict","reason":"OwnershipConflict"})
    );
}

#[test]
fn skipped_incomplete_or_unknown_probes_cannot_succeed() {
    for (expect, value) in [
        (
            ProbeExpect::Http2xx,
            json!({"ok":true,"status":"skipped","status_code":200}),
        ),
        (ProbeExpect::Http2xx, json!({"ok":true,"status_code":503})),
        (ProbeExpect::Http2xx, json!({"ok":false,"status_code":200})),
        (ProbeExpect::Dns, json!({"ok":true,"status":"unknown"})),
        (ProbeExpect::Dns, Value::Null),
        (
            ProbeExpect::Tcp,
            json!({"ok":true,"dns":{"ok":false},"ip":{"ok":true}}),
        ),
    ] {
        assert_ne!(Observation::probe(expect, &value).state, "Ready", "{value}");
    }
}

#[test]
fn readiness_checks_ingress_routes_claim_backends_and_host_aliases() {
    let mut environment: Environment = serde_yaml::from_str(include_str!(
        "../../../tests/fixtures/validate/valid-kubernetes.yaml"
    ))
    .unwrap();
    environment.spec.ingress = Some(
        serde_json::from_value(json!({
            "routes":[{"host":"web.svc.kube-lab.vz.test","to":"kube-worker:80"}]
        }))
        .unwrap(),
    );
    environment.spec.service_claims = serde_json::from_value(json!({
        "api":{"kind":"ingress","host":"api.svc.kube-lab.vz.test","backend":{
            "kubernetes":{"cluster":"dev","namespace":"app","service":"api","port":8080}
        }},
        "site":{"kind":"ingress","host":"site.svc.kube-lab.vz.test","backend":{"vm":"kube-worker","port":8080}}
    })).unwrap();
    let runtime = json!([{"vm_id":"kube-lab/kube-server","state":"unknown"}]);
    let activity = Activity::new(&environment, &runtime);
    for (host, expected) in [
        ("web.svc.kube-lab.vz.test", "kube-worker"),
        ("site.localhost", "kube-worker"),
        ("API.svc.kube-lab.vz.test.", "kube-server"),
        ("api.localhost", "kube-server"),
        ("kube-worker.lan.kube-lab.vz.test", "kube-worker"),
    ] {
        let probe = crate::config::ObservabilityProbe {
            name: "probe".into(),
            from: "host".into(),
            target: format!("https://{host}:8443/ready"),
            expect: ProbeExpect::Http2xx,
        };
        assert_eq!(
            activity.inactive_probe_vm(&probe).as_deref(),
            Some(expected)
        );
    }
}
