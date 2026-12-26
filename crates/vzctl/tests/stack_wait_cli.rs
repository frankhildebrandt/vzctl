//! Exercise the real CLI with a private state directory, fake Unix socket and
//! loopback HTTP fixture. No installed daemon, VM, DNS listener or DB is used.
use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::process::{Child, Command, Output, Stdio};
use std::time::{Duration, Instant};

struct Lab {
    root: tempfile::TempDir,
    supervisor: UnixListener,
    http: TcpListener,
}

struct Running(Option<Child>);

impl Drop for Running {
    fn drop(&mut self) {
        if let Some(child) = &mut self.0 {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

impl Lab {
    fn new() -> Self {
        let root = tempfile::tempdir_in("/tmp").unwrap();
        let supervisor = UnixListener::bind(root.path().join("vz.sock")).unwrap();
        supervisor.set_nonblocking(true).unwrap();
        let http = TcpListener::bind("127.0.0.1:0").unwrap();
        http.set_nonblocking(true).unwrap();
        let mut document: Value = serde_yaml::from_str(include_str!(
            "fixtures/validate/valid-data-sources-loopback.yaml"
        ))
        .unwrap();
        document["metadata"]["name"] = json!("not-the-project");
        document["spec"]["vms"]["db"] =
            json!({"from":"ubuntu-base","disk":"4G","networks":[{"name":"lan","ip":"10.90.0.11"}]});
        document["spec"]["observability"] = json!({"probes":[
            {"name":"api","from":"host","target":format!("http://{}/ready?redacted=PRIVATE",http.local_addr().unwrap()),"expect":"http_2xx"},
            {"name":"guest","from":"web","target":"https://example.invalid/","expect":"http_2xx"},
            {"name":"dns","from":"web","target":"db.lan.loopback.vz.test","expect":"dns"},
            {"name":"tcp","from":"host","target":"10.90.0.11:5432","expect":"tcp"}
        ]});
        document["spec"]["serviceProviders"] = json!({"database":{"kind":"postgres","via":"db",
            "endpoint":"127.0.0.1:5432","adminUser":"postgres","passwordFile":"admin"}});
        document["spec"]["serviceClaims"] = json!({"app-db":{"kind":"postgres","database":"app"}});
        fs::write(
            root.path().join("hypernetwork.config.yaml"),
            serde_yaml::to_string(&document).unwrap(),
        )
        .unwrap();
        fs::write(root.path().join("admin"), "PRIVATE-CREDENTIAL").unwrap();
        Self {
            root,
            supervisor,
            http,
        }
    }

    fn command(&self) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_vzctl"));
        command
            .env("VZCTL_STATE_DIR", self.root.path())
            .env("HOME", self.root.path())
            .current_dir(self.root.path())
            .stdin(Stdio::null());
        command
    }

    fn run(&self, args: &[&str], mut serve: impl FnMut(&Child)) -> Output {
        let child = self
            .command()
            .args(args)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut running = Running(Some(child));
        let child = running.0.as_mut().unwrap();
        let start = Instant::now();
        while child.try_wait().unwrap().is_none() {
            assert!(
                start.elapsed() < Duration::from_secs(12),
                "hung CLI: {args:?}"
            );
            serve(child);
            std::thread::sleep(Duration::from_millis(2));
        }
        running.0.take().unwrap().wait_with_output().unwrap()
    }

    fn request(&self) -> Option<(UnixStream, Value)> {
        let (stream, _) = self.supervisor.accept().ok()?;
        stream.set_nonblocking(false).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let mut line = String::new();
        BufReader::new(&stream).read_line(&mut line).unwrap();
        Some((stream, serde_json::from_str(&line).unwrap()))
    }

    fn get(&self) -> Option<TcpStream> {
        let (stream, _) = self.http.accept().ok()?;
        stream.set_nonblocking(false).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(1)))
            .unwrap();
        let mut lines = BufReader::new(&stream).lines();
        assert_eq!(
            lines.next().unwrap().unwrap(),
            "GET /ready?redacted=PRIVATE HTTP/1.1"
        );
        for line in lines {
            if line.unwrap().is_empty() {
                break;
            }
        }
        Some(stream)
    }

    fn inventory_only(&self, runtime: &Value) {
        if let Some((stream, request)) = self.request() {
            assert_eq!(request["method"], "vm.list");
            reply(stream, runtime);
        }
    }

    /// Seed a genuine, matching controller record via a simulated provider.
    /// No guest command is run, and wait may never request vm.exec itself.
    fn ready_claim(&self) {
        let mut stdout = ["VZCTL_RESULT:{\"changed\":true}\n", "VZCTL_READY\n"].into_iter();
        let output = self.run(&["controller", "reconcile", "--format", "json"], |_| {
            if let Some((stream, request)) = self.request() {
                assert_eq!(request["method"], "vm.exec");
                assert_eq!(request["params"]["vm_id"], "loopback/db");
                assert_eq!(request["params"]["cmd"][0], "psql");
                reply(
                    stream,
                    &json!({"exit":0,"stdout":stdout.next().unwrap(),"stderr":"PRIVATE"}),
                );
            }
        });
        assert!(output.status.success(), "{output:?}");
        assert!(stdout.next().is_none());
    }
}

fn running() -> Value {
    json!([{"vm_id":"loopback/web","state":"running"},{"vm_id":"loopback/db","state":"running"}])
}

fn reply(mut stream: UnixStream, result: &Value) {
    writeln!(
        stream,
        "{}",
        json!({"jsonrpc":"2.0","id":1,"result":result})
    )
    .unwrap();
}

fn envelope(output: Output, code: i32) -> Value {
    assert_eq!(output.status.code(), Some(code), "{output:?}");
    assert_eq!(
        output.stdout.split(|byte| *byte == b'\n').count(),
        2,
        "{output:?}"
    );
    let value: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["apiVersion"], "vzctl.dev/v1");
    assert_eq!(value["command"], "stack.wait");
    assert_eq!(value["exit_code"], code);
    assert_eq!(value["status"], if code == 0 { "ok" } else { "fail" });
    assert!(value["summary"]["message"].is_string());
    assert!(!value.to_string().contains("PRIVATE"));
    assert!(!String::from_utf8_lossy(&output.stderr).contains("PRIVATE"));
    value
}

#[test]
fn rejects_empty_unknown_or_invalid_selection_before_any_io_to_supervisor() {
    let lab = Lab::new();
    for (flags, code) in [
        (vec![], 3),
        (vec!["--probe", "api", "--claim", "missing"], 3),
        (vec!["--probe", "missing"], 3),
        (vec!["--timeout", "0", "--probe", "api"], 3),
        (vec!["--timeout", "1.5", "--probe", "api"], 3),
        (
            vec!["--timeout", "18446744073709551615", "--probe", "api"],
            3,
        ),
        (vec!["--probe"], 2),
        (vec!["--unknown"], 2),
        (vec!["--format", "html"], 2),
    ] {
        for args in [
            [vec!["stack", "wait", "--format", "json"], flags.clone()].concat(),
            [
                vec!["stack", "wait"],
                flags.clone(),
                vec!["--format", "json"],
            ]
            .concat(),
        ] {
            let output = lab.run(&args, |_| assert!(lab.request().is_none()));
            envelope(output, code);
        }
    }
    assert!(lab.request().is_none());
    assert!(!lab.root.path().join("controllers").exists());
}

#[test]
fn unreachable_or_malformed_supervisor_is_not_a_stopped_stack() {
    let lab = Lab::new();
    let args = ["stack", "wait", "--probe", "guest", "--format", "json"];
    let absent = lab
        .command()
        .args(args)
        .env("VZCTL_STATE_DIR", lab.root.path().join("absent"))
        .output()
        .unwrap();
    assert_eq!(
        envelope(absent, 10)["targets"][0]["reason"],
        "SupervisorUnavailable"
    );
    let output = lab.run(&args, |_| {
        lab.inventory_only(&json!([{"vm_id":"loopback/web"}]))
    });
    let result = envelope(output, 10);
    assert!(result["summary"]["message"]
        .as_str()
        .unwrap()
        .contains("malformed"));
}

#[test]
fn host_http_recovers_and_waits_for_selected_claim_only() {
    let lab = Lab::new();
    lab.ready_claim();
    let config = lab.root.path().join("hypernetwork.config.yaml");
    let original = fs::read(&config).unwrap();
    let directory = fs::read_dir(lab.root.path().join("controllers"))
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    fs::set_permissions(&directory, fs::Permissions::from_mode(0o500)).unwrap();
    let snapshot = directory.join("snapshot.json");
    let before = fs::read(&snapshot).unwrap();
    let mut codes = [503, 204].into_iter();
    let output = lab.run(
        &[
            "stack",
            "wait",
            "-C",
            ".",
            "--probe",
            "api",
            "--claim",
            "app-db",
            "--probe",
            "api",
            "--timeout",
            "6",
            "--format",
            "json",
        ],
        |_| {
            // The unselected guest probes depend on the stopped web VM.
            lab.inventory_only(&json!([{"vm_id":"loopback/db","state":"running"}]));
            if let Some(mut stream) = lab.get() {
                let code = codes.next().unwrap();
                write!(
                    stream,
                    "HTTP/1.1 {code} Test\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                )
                .unwrap();
            }
        },
    );
    let mode = fs::metadata(&directory).unwrap().permissions().mode();
    fs::set_permissions(&directory, fs::Permissions::from_mode(0o700)).unwrap();
    let result = envelope(output, 0);
    assert!(codes.next().is_none());
    assert_eq!(result["targets"].as_array().unwrap().len(), 2);
    assert_eq!(result["targets"][0]["kind"], "probe");
    assert_eq!(result["targets"][0]["name"], "api");
    assert_eq!(result["targets"][0]["reason"], "Http204");
    assert_eq!(result["targets"][1]["kind"], "claim");
    assert_eq!(result["targets"][1]["name"], "app-db");
    assert_eq!(result["targets"][1]["reason"], "Reconciled");
    for target in result["targets"].as_array().unwrap() {
        assert_eq!(target["state"], "Ready");
        assert_eq!(target["checked_in_last_round"], true);
        assert!(target["elapsed_ms"].as_u64().unwrap() >= 500);
    }
    assert_eq!(mode & 0o777, 0o500);
    assert_eq!(fs::read(snapshot).unwrap(), before);
    assert_eq!(fs::read(config).unwrap(), original);
    assert!(!lab
        .root
        .path()
        .join(".hypernetwork.config.yaml.lock")
        .exists());
}

#[test]
fn claim_appearing_after_the_first_round_is_read_without_creating_state() {
    let lab = Lab::new();
    lab.ready_claim();
    let state = lab.root.path().join("controllers");
    let staged = lab.root.path().join("staged");
    fs::rename(&state, &staged).unwrap();
    let mut rounds = 0;
    let args = [
        "stack",
        "wait",
        "--config",
        "hypernetwork.config.yaml",
        "--claim",
        "app-db",
        "--timeout",
        "5",
        "--format",
        "json",
    ];
    let output = lab.run(&args, |_| {
        if let Some((stream, request)) = lab.request() {
            assert_eq!(request["method"], "vm.list");
            rounds += 1;
            if rounds == 2 {
                assert!(!state.exists());
                fs::rename(&staged, &state).unwrap();
            }
            reply(stream, &running());
        }
    });
    let result = envelope(output, 0);
    assert_eq!(rounds, 2);
    assert_eq!(result["targets"][0]["state"], "Ready");
}

#[test]
fn stopped_and_unknown_vms_block_probes_and_a_previously_ready_claim() {
    let lab = Lab::new();
    lab.ready_claim();
    let args = [
        "stack",
        "wait",
        "--probe",
        "guest",
        "--claim",
        "app-db",
        "--probe",
        "tcp",
        "--timeout",
        "1",
        "--format",
        "json",
    ];
    let runtime = json!([
        {"vm_id":"loopback/web","state":"unexpected"},
        {"vm_id":"other/db","state":"running"}
    ]);
    let output = lab.run(&args, |_| lab.inventory_only(&runtime));
    let targets = &envelope(output, 124)["targets"];
    assert_eq!(targets[0]["state"], "Unknown");
    assert_eq!(targets[0]["vm_state"], "unexpected");
    for index in [1, 2] {
        assert_eq!(targets[index]["state"], "Skipped");
        assert_eq!(targets[index]["reason"], "vm_stopped");
        assert_eq!(targets[index]["vm"], "db");
    }
}

#[test]
fn changed_claim_and_failed_http_keep_distinct_timeout_reasons() {
    let lab = Lab::new();
    lab.ready_claim();
    let config = lab.root.path().join("hypernetwork.config.yaml");
    let mut document: Value = serde_yaml::from_slice(&fs::read(&config).unwrap()).unwrap();
    document["spec"]["serviceClaims"]["app-db"]["database"] = json!("changed");
    fs::write(config, serde_yaml::to_string(&document).unwrap()).unwrap();
    let args = [
        "stack",
        "wait",
        "--claim",
        "app-db",
        "--probe",
        "guest",
        "--timeout",
        "1",
        "--format",
        "json",
    ];
    let output = lab.run(&args, |_| {
        if let Some((stream, request)) = lab.request() {
            match request["method"].as_str().unwrap() {
                "vm.list" => reply(stream, &running()),
                "vm.agent.network_probe" => {
                    assert_eq!(request["params"]["vm_id"], "loopback/web");
                    let result =
                        json!({"classification":"captive","status_code":503,"error":"PRIVATE"});
                    reply(stream, &result);
                }
                other => panic!("unexpected RPC {other}"),
            }
        }
    });
    let result = envelope(output, 124);
    assert_eq!(result["targets"][0]["state"], "Pending");
    assert_eq!(result["targets"][0]["reason"], "DesiredStateChanged");
    assert_eq!(result["targets"][1]["state"], "Failed");
    assert_eq!(result["targets"][1]["reason"], "Http503");
}

fn interrupt(child: &Child) {
    // SAFETY: this is our own unreaped CLI child, so its PID cannot be reused.
    assert_eq!(unsafe { libc::kill(child.id() as i32, libc::SIGINT) }, 0);
}

#[test]
fn silent_guest_rpc_is_cut_off_at_the_overall_deadline() {
    let lab = Lab::new();
    let mut held = None;
    let output = lab.run(
        &[
            "stack",
            "wait",
            "--probe",
            "guest",
            "--timeout",
            "1",
            "--format",
            "json",
        ],
        |_| {
            if let Some((mut stream, request)) = lab.request() {
                match request["method"].as_str().unwrap() {
                    "vm.list" => reply(stream, &running()),
                    "vm.agent.network_probe" => {
                        let timeout = request["params"]["timeout_ms"].as_u64().unwrap();
                        assert!((100..1000).contains(&timeout));
                        stream.write_all(b"{\"result\":").unwrap();
                        held = Some(stream);
                    }
                    other => panic!("unexpected RPC {other}"),
                }
            }
        },
    );
    let result = envelope(output, 124);
    assert_eq!(held.unwrap().read(&mut [0]).unwrap(), 0);
    assert!((1000..2500).contains(&result["summary"]["elapsed_ms"].as_u64().unwrap()));
    assert_eq!(result["targets"][0]["state"], "Unknown");
    assert_eq!(result["targets"][0]["reason"], "Timeout");
}

#[test]
fn interrupt_cuts_off_outstanding_inventory_without_another_query() {
    let lab = Lab::new();
    let mut held = None;
    let output = lab.run(
        &["stack", "wait", "--claim", "app-db", "--format", "json"],
        |child| {
            if let Some((stream, request)) = lab.request() {
                assert_eq!(request["method"], "vm.list");
                assert!(held.is_none());
                held = Some(stream);
                interrupt(child);
            }
        },
    );
    let result = envelope(output, 130);
    assert_eq!(held.unwrap().read(&mut [0]).unwrap(), 0);
    assert_eq!(result["summary"]["timeout_seconds"], 120);
    assert_eq!(result["targets"][0]["reason"], "Interrupted");
    assert!(!lab.root.path().join("controllers").exists());
}

#[test]
fn interrupt_terminates_the_http_child_even_when_only_the_cli_gets_sigint() {
    let lab = Lab::new();
    let mut held = None;
    let output = lab.run(
        &["stack", "wait", "--probe", "api", "--format", "json"],
        |child| {
            lab.inventory_only(&running());
            if let Some(stream) = lab.get() {
                assert!(held.is_none());
                held = Some(stream);
                interrupt(child);
            }
        },
    );
    envelope(output, 130);
    // The peer must close promptly, before curl's own two-second timeout.
    assert_eq!(held.unwrap().read(&mut [0]).unwrap(), 0);
}

#[test]
fn human_output_uses_guest_dns_answers_without_requiring_a_tcp_connection() {
    let lab = Lab::new();
    let output = lab.run(&["stack","wait","--probe","dns","--timeout","5"], |_| {
        if let Some((stream, request)) = lab.request() {
            match request["method"].as_str().unwrap() {
                "vm.list" => reply(stream, &running()),
                "vm.agent.network_probe" => {
                    assert_eq!(request["params"]["via"], "dns");
                    assert_eq!(request["params"]["vm_id"], "loopback/web");
                    reply(stream, &json!({"dns":{"ok":false,"error_stage":"tcp","resolved_ips":["10.90.0.11"]}}));
                }
                other => panic!("unexpected RPC {other}"),
            }
        }
    });
    assert!(output.status.success(), "{output:?}");
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(stdout.contains("probe dns: Ready (Resolved,"), "{stdout}");
}
