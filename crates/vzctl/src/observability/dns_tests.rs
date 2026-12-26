use super::tests::status_ingress_environment;
use super::*;
use std::os::unix::net::UnixListener;

const NAME: &str = "db.lan.demo.vz.test";

fn probe(expect: ProbeExpect, target: &str) -> ObservabilityProbe {
    ObservabilityProbe {
        name: "check-db".into(),
        from: "web".into(),
        target: target.into(),
        expect,
    }
}

fn run_guest_probe(expect: ProbeExpect, target: &str, reply: Value) -> (Value, StatusReport) {
    let mut environment = status_ingress_environment();
    environment.spec.observability.probes = vec![probe(expect, target)];
    let runtime = json!([{"vm_id":"demo/web", "state":"running"}]);
    let root = tempfile::tempdir_in("/tmp").unwrap();
    let socket = root.path().join("rpc.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let (send, receive) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut line = String::new();
        BufReader::new(&stream).read_line(&mut line).unwrap();
        let request: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(request["method"], "vm.agent.network_probe");
        writeln!(
            stream,
            "{}",
            json!({"jsonrpc":"2.0", "id":request["id"], "result":reply})
        )
        .unwrap();
        send.send(request["params"].clone()).unwrap();
    });
    let mut report = StatusReport {
        health: Health::Ok,
        project: "demo".into(),
        vms: vec![json!({"id":"demo/web", "probes":[]})],
        stack: json!({}),
        warnings: vec![],
    };
    let probes = apply_yaml_probes(
        &environment,
        &socket,
        &Activity::new(&environment, &runtime),
        &mut report.vms,
        &mut report.warnings,
        &mut report.health,
    );
    assert_eq!(report.vms[0]["probes"][0]["result"], probes[0]["result"]);
    report.stack["probes"] = json!(probes);
    (receive.recv_timeout(PROBE_TIMEOUT).unwrap(), report)
}

#[test]
fn guest_dns_uses_only_guest_answers_even_after_refused_or_timed_out_tcp() {
    let ips = json!(["10.90.0.11", "fd00::11"]);
    for (target, rpc_target, reply) in [
        (
            NAME,
            "db.lan.demo.vz.test:22",
            json!({
                "dns":{"ok":false, "resolved_ips":ips, "error_stage":"tcp", "error":"connection refused"},
                "resolved_ips":ips, "error_stage":"tcp", "error":"connection refused"
            }),
        ),
        (
            "db.lan.demo.vz.test:8443",
            "db.lan.demo.vz.test:8443",
            json!({"resolved_ips":ips, "error_stage":"timeout"}),
        ),
        (
            NAME,
            "db.lan.demo.vz.test:22",
            json!({"dns":{"ok":true, "resolved_ips":ips}}),
        ),
    ] {
        let (params, report) = run_guest_probe(ProbeExpect::Dns, target, reply);
        assert_eq!(
            params,
            json!({"vm_id":"demo/web", "target":rpc_target, "via":"dns", "timeout_ms":2000})
        );
        assert_eq!(
            report.stack["probes"][0]["result"],
            json!({"ok":true, "resolved_ips":ips})
        );
        assert_eq!(report.health, Health::Ok);
        assert!(report.warnings.is_empty());
    }
}

#[test]
fn guest_dns_rejects_ip_fallback_and_malformed_replies() {
    for reply in [
        json!({"dns":{"ok":false, "error_stage":"dns", "error":"no such host"},
               "ip":{"ok":true}, "chosen_ip":"10.90.0.11"}),
        json!({"dns":{"ok":true}, "resolved_ips":[]}),
        json!({"resolved_ips":["bad address"]}),
        json!({"resolved_ips":[null]}),
        json!({"resolved_ips":"10.90.0.11"}),
        json!({"resolved_ips":["10.90.0.11"], "error_stage":"dns"}),
        json!({"resolved_ips":["10.90.0.11"], "dns":{"error_stage":"proto"}}),
        json!({"resolved_ips":["10.90.0.11"], "via":"ip"}),
        json!({"resolved_ips":["10.90.0.11"], "dns":false}),
        json!({"ok":true}),
        json!(false),
        json!([]),
        json!(null),
    ] {
        let (_, report) = run_guest_probe(ProbeExpect::Dns, NAME, reply.clone());
        let envelope = report.envelope(Duration::ZERO, false);
        assert_eq!(
            envelope["stack"]["probes"][0]["result"]["ok"], false,
            "{reply}"
        );
        assert_eq!(envelope["summary"]["health"], "degraded");
        assert_eq!(envelope["exit_code"], EXIT_DEGRADED);
        assert_eq!(report.warnings.len(), 1);
        assert_eq!(report.warnings[0].code, DNS_GUEST_PROBE_FAIL);
        assert_eq!(report.warnings[0].vm_id.as_deref(), Some("demo/web"));
    }
}

#[test]
fn guest_dns_skips_stopped_source_or_target() {
    let mut environment = status_ingress_environment();
    let mut db = environment.spec.vms["web"].clone();
    db.networks[0].ip = "10.90.0.11".into();
    environment.spec.vms.insert("db".into(), db);
    environment.spec.observability.probes = vec![probe(ProbeExpect::Dns, NAME)];
    for (running, stopped) in [("demo/web", "db"), ("demo/db", "web")] {
        let mut health = Health::Ok;
        let mut warnings = Vec::new();
        let reports = apply_yaml_probes(
            &environment,
            Path::new("/unused"),
            &Activity::new(&environment, &json!([{"vm_id":running, "state":"running"}])),
            &mut [],
            &mut warnings,
            &mut health,
        );
        assert_eq!(reports[0]["result"], skipped(Some(stopped)));
        assert_eq!(health, Health::Ok);
        assert!(warnings.is_empty());
    }
}

#[test]
fn guest_dns_requires_a_name_even_when_the_agent_would_echo_a_literal_ip() {
    let environment = status_ingress_environment();
    for target in ["10.90.0.11", "10.90.0.11:22", "fd00::11", "[fd00::11]:22"] {
        let result = run_declared_probe(
            &environment,
            Path::new("/unused"),
            &probe(ProbeExpect::Dns, target),
        );
        assert_eq!(result["ok"], false);
        assert_eq!(result["error"], "guest DNS probe requires a hostname");
    }
}

#[test]
fn declared_probe_failures_keep_their_protocol_in_watch_events() {
    for (expect, target, reply, code) in [
        (
            ProbeExpect::Dns,
            NAME,
            json!({"error_stage":"dns"}),
            DNS_GUEST_PROBE_FAIL,
        ),
        (
            ProbeExpect::Tcp,
            "10.90.0.11:22",
            json!({
                "dns":{"ok":false, "resolved_ips":["10.90.0.11"], "error_stage":"tcp"},
                "ip":{"ok":false}
            }),
            TCP_PROBE_FAIL,
        ),
        (ProbeExpect::Tcp, "10.90.0.11:22", json!([]), TCP_PROBE_FAIL),
        (
            ProbeExpect::Tcp,
            "10.90.0.11:22",
            json!({"dns":{"ok":false, "error_stage":"dns"}, "ip":{"ok":true}}),
            DNS_GUEST_PROBE_FAIL,
        ),
        (
            ProbeExpect::Tcp,
            "10.90.0.11:22",
            json!({"dns":{"ok":false, "resolved_ips":["10.90.0.12"], "error_stage":"timeout"}, "ip":{"ok":true}}),
            TCP_PROBE_FAIL,
        ),
        (
            ProbeExpect::Http2xx,
            "https://db.lan.demo.vz.test/",
            json!({
                "classification":"captive", "status_code":503
            }),
            HTTP_PROBE_FAIL,
        ),
        (
            ProbeExpect::Http2xx,
            "https://db.lan.demo.vz.test/",
            json!({"classification":"offline","phase":"dns","error_code":"dns"}),
            DNS_GUEST_PROBE_FAIL,
        ),
    ] {
        let (_, report) = run_guest_probe(expect, target, reply);
        assert_eq!(report.health, Health::Degraded);
        let mut events = Vec::new();
        write_watch_report(&mut events, &report, Some("probe.*"), &[]).unwrap();
        let event: Value = serde_json::from_slice(&events).unwrap();
        assert_eq!(
            event["type"],
            format!("probe.{}", code.to_ascii_lowercase())
        );
        assert_eq!(event["code"], code);
        assert_eq!(event["vm_id"], "demo/web");
    }
}
