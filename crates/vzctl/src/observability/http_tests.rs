use super::tests::status_ingress_environment;
use super::*;
use std::net::TcpListener;

fn run_host_probe(target: String, expected_health: Health) -> Value {
    let mut environment = status_ingress_environment();
    environment.spec.observability.probes = vec![ObservabilityProbe {
        name: "ready".into(),
        from: "host".into(),
        target,
        expect: ProbeExpect::Http2xx,
    }];
    let mut warnings = Vec::new();
    let mut health = Health::Ok;
    let reports = apply_yaml_probes(
        &environment,
        Path::new("/unused"),
        &Activity::new(&environment, &json!([])),
        &mut [],
        &mut warnings,
        &mut health,
    );
    assert_eq!(health, expected_health, "{reports:?}");
    assert_eq!(warnings.len(), usize::from(health == Health::Degraded));
    reports[0]["result"].clone()
}

fn check_response(response: &'static [u8], status: Option<u16>, ok: bool) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let target = format!(
        "http://{}/ready?check=node[1-2]",
        listener.local_addr().unwrap()
    );
    let (send, receive) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        stream.set_read_timeout(Some(PROBE_TIMEOUT)).unwrap();
        let mut lines = BufReader::new(&stream).lines();
        let request = lines.next().transpose().unwrap();
        for line in lines {
            if line.unwrap().is_empty() {
                break;
            }
        }
        stream.write_all(response).unwrap();
        send.send(request).unwrap();
    });

    let result = run_host_probe(target, if ok { Health::Ok } else { Health::Degraded });
    assert_eq!(result["ok"], ok, "{result}");
    assert_eq!(result["status_code"], json!(status), "{result}");
    assert_eq!(
        receive.recv_timeout(PROBE_TIMEOUT).unwrap().as_deref(),
        Some("GET /ready?check=node[1-2] HTTP/1.1")
    );
}

#[test]
fn host_http_rejects_server_error_on_reachable_port() {
    check_response(
        b"HTTP/1.1 500 Error\r\nContent-Length: 3\r\n\r\n200",
        Some(500),
        false,
    );
}

#[test]
fn host_http_requires_a_complete_2xx_response() {
    check_response(
        b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n500",
        Some(200),
        true,
    );
    check_response(b"HTTP/1.1 204 No Content\r\n\r\n", Some(204), true);
    check_response(
        b"HTTP/1.1 302 Found\r\nLocation: /ok\r\nContent-Length: 0\r\n\r\n",
        Some(302),
        false,
    );
}

#[test]
fn host_http_rejects_aborts_before_and_after_headers() {
    check_response(b"", None, false);
    check_response(
        b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabc",
        Some(200),
        false,
    );
}

#[test]
fn host_http_skips_a_stopped_ingress_dependency() {
    for path in ["app.svc.demo.vz.test/ready", "APP.svc.demo.vz.test?ready=1"] {
        let result = run_host_probe(format!("https://{path}"), Health::Ok);
        assert_eq!(result, skipped(Some("web")));
    }
}

#[test]
fn guest_http_uses_the_guest_resolver_and_requires_a_successful_status() {
    let root = tempfile::tempdir_in("/tmp").unwrap();
    let socket = root.path().join("vz.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    let environment = status_ingress_environment();
    let probe = ObservabilityProbe {
        name: "guest".into(),
        from: "web".into(),
        target: "https://db.lan.demo.vz.test/ready".into(),
        expect: ProbeExpect::Http2xx,
    };
    for (reply, ok) in [
        (json!({"classification":"online","status_code":204}), true),
        (json!({"classification":"captive","status_code":302}), false),
        (json!({"classification":"online","status_code":503}), false),
        (
            json!({"classification":"offline","error_code":"tls"}),
            false,
        ),
        (json!(null), false),
    ] {
        std::thread::scope(|scope| {
            let server = scope.spawn(|| {
                let (mut stream, _) = listener.accept().unwrap();
                let mut line = String::new();
                BufReader::new(&stream).read_line(&mut line).unwrap();
                let request: Value = serde_json::from_str(&line).unwrap();
                assert_eq!(request["method"], "vm.agent.network_probe");
                assert_eq!(request["params"], json!({
                    "vm_id":"demo/web", "url":probe.target, "timeout_ms":PROBE_TIMEOUT.as_millis()
                }));
                writeln!(stream, "{}", json!({"jsonrpc":"2.0","id":request["id"],"result":reply})).unwrap();
            });
            let actual = run_declared_probe(&environment, &socket, &probe);
            assert_eq!(actual["ok"], ok, "{actual}");
            server.join().unwrap();
        });
    }
}
