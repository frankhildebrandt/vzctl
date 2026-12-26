use super::*;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};

use std::thread;
use std::time::{SystemTime, UNIX_EPOCH};

fn temp_state() -> PathBuf {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let seq = COUNTER.fetch_add(1, Ordering::Relaxed);
    let path = PathBuf::from("/private/tmp")
        .join(format!("vzctl-vm-{}-{nonce}-{seq}", std::process::id()));
    fs::create_dir_all(path.join("vms")).unwrap();
    path
}

fn write_bundle(state: &Path, id: &str, roles: &[&str]) {
    let bundle = state.join("vms").join(id);
    fs::create_dir_all(&bundle).unwrap();
    fs::write(
        bundle.join("vm.json"),
        serde_json::to_string_pretty(&json!({
            "apiVersion": "vzctl.dev/vm-bundle/v1",
            "managed-by": "vzctl",
            "vm_id": id,
            "roles": roles,
        }))
        .unwrap(),
    )
    .unwrap();
}

fn write_bundle_with_resources(state: &Path, id: &str, cpus: u32, memory_mib: u64) {
    let bundle = state.join("vms").join(id);
    fs::create_dir_all(&bundle).unwrap();
    fs::write(
        bundle.join("vm.json"),
        serde_json::to_string_pretty(&json!({
            "apiVersion": "vzctl.dev/vm-bundle/v1",
            "managed-by": "vzctl",
            "vm_id": id,
            "roles": [],
            "resources": {
                "cpus": cpus,
                "memory_mib": memory_mib,
            },
        }))
        .unwrap(),
    )
    .unwrap();
}

#[test]
fn console_socket_component_matches_daemon_contract() {
    assert_eq!(
        socket_file_component("monitos/monitos-main"),
        "44da7bb0f51beebe"
    );
}

#[test]
fn start_rpc_waits_for_supervisor_lock_handoff_beyond_old_client_deadline() {
    let state = temp_state();
    let socket = state.join("handoff.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut request = String::new();
        BufReader::new(stream.try_clone().unwrap())
            .read_line(&mut request)
            .unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&request).unwrap()["method"],
            "vm.start"
        );
        // Deliberately model the supervisor's two bounded lock phases. This
        // response arrives after the old 5s client deadline, not a test race.
        thread::sleep(Duration::from_millis(5500));
        let _ = writeln!(
            stream,
            "{}",
            json!({
                "jsonrpc": "2.0", "id": 1,
                "result": {"vm_id": "lab/ops", "state": "starting", "pid": 123}
            })
        );
    });
    let result = rpc(
        &socket,
        "vm.start",
        json!({"vm_id": "lab/ops", "bundle": "/unused"}),
    );
    server.join().unwrap();
    fs::remove_dir_all(state).unwrap();
    assert_eq!(result.unwrap()["state"], "starting");
}

#[test]
fn parse_lifecycle_commands() {
    let list = parse(
        ["list".into(), "--format".into(), "json".into()].into_iter(),
        false,
    )
    .unwrap();
    assert_eq!(list.operation, Operation::List);
    assert_eq!(list.format, Format::Json);

    let probe = parse(
        [
            "probe".into(),
            "neti/neti-home".into(),
            "--target".into(),
            "main-node.core.neti.vz.test:4222".into(),
            "--via".into(),
            "both".into(),
        ]
        .into_iter(),
        false,
    )
    .unwrap();
    assert_eq!(
        probe.operation,
        Operation::Probe {
            id: "neti/neti-home".into(),
            target: "main-node.core.neti.vz.test:4222".into(),
            via: ProbeVia::Both,
            timeout_ms: 5_000,
        }
    );

    let health = parse(["health".into(), "web".into()].into_iter(), false).unwrap();
    assert_eq!(health.operation, Operation::Health { id: "web".into() });
    let stats = parse(["stats".into(), "web".into()].into_iter(), false).unwrap();
    assert_eq!(stats.operation, Operation::Stats { id: "web".into() });

    let start = parse(["start".into(), "web".into()].into_iter(), false).unwrap();
    assert_eq!(start.operation, Operation::Start { id: "web".into() });

    let restart = parse(["restart".into(), "web".into()].into_iter(), false).unwrap();
    assert_eq!(restart.operation, Operation::Restart { id: "web".into() });

    let stop = parse(
        ["stop".into(), "web".into(), "--wait".into(), "false".into()].into_iter(),
        false,
    )
    .unwrap();
    assert_eq!(
        stop.operation,
        Operation::Stop {
            id: "web".into(),
            wait: false
        }
    );

    let delete = parse(
        ["delete".into(), "web".into(), "--force".into()].into_iter(),
        false,
    )
    .unwrap();
    assert_eq!(
        delete.operation,
        Operation::Delete {
            id: "web".into(),
            force: true,
            expected_instance_id: None,
        }
    );

    let modify = parse(
        [
            "modify".into(),
            "web".into(),
            "--cpus".into(),
            "4".into(),
            "--memory".into(),
            "2G".into(),
            "--format".into(),
            "json".into(),
        ]
        .into_iter(),
        false,
    )
    .unwrap();
    assert_eq!(
        modify.operation,
        Operation::Modify {
            id: "web".into(),
            cpus: Some(4),
            memory_mib: Some(2048),
            graphics: None,
        }
    );
    assert_eq!(modify.format, Format::Json);
}

#[test]
fn tty_exec_env_defaults_portable_term() {
    let empty = BTreeMap::new();
    assert_eq!(
        tty_exec_env(&empty).get("TERM").map(String::as_str),
        Some("xterm-256color")
    );
    let mut explicit = BTreeMap::new();
    explicit.insert("TERM".into(), "vt100".into());
    assert_eq!(
        tty_exec_env(&explicit).get("TERM").map(String::as_str),
        Some("vt100")
    );
}

#[test]
fn parse_agent_upgrade_accepts_vm_id_or_all() {
    let upgrade = parse(
        [
            "agent".into(),
            "upgrade".into(),
            "demo/web".into(),
            "--format".into(),
            "json".into(),
        ]
        .into_iter(),
        false,
    )
    .unwrap();
    assert_eq!(
        upgrade.operation,
        Operation::AgentUpgrade {
            all: false,
            id: Some("demo/web".into()),
        }
    );
    let all = parse(
        ["agent".into(), "upgrade".into(), "--all".into()].into_iter(),
        false,
    )
    .unwrap();
    assert_eq!(
        all.operation,
        Operation::AgentUpgrade {
            all: true,
            id: None,
        }
    );
}

#[test]
fn parse_modify_requires_at_least_one_resource() {
    let err = parse(["modify".into(), "web".into()].into_iter(), false).unwrap_err();
    assert_eq!(err.code, EXIT_USAGE);
}

#[test]
fn modify_graphics_without_changing_cpu_or_memory() {
    let _guard = crate::test_env::lock();
    let state = temp_state();
    write_bundle_with_resources(&state, "desk", 4, 4096);
    let socket = state.join("vz.sock");
    for (flag, expected) in [("on", true), ("off", false)] {
        let args = ["modify", "desk", "--graphics", flag];
        let options = parse(args.into_iter().map(String::from), false).unwrap();
        let previous = std::env::var_os("VZCTL_STATE_DIR");
        std::env::set_var("VZCTL_STATE_DIR", &state);
        let result = execute(&options, &socket);
        if let Some(value) = previous {
            std::env::set_var("VZCTL_STATE_DIR", value);
        } else {
            std::env::remove_var("VZCTL_STATE_DIR");
        }
        let resources = &result.unwrap()["vm"]["resources"];
        assert_eq!(resources["cpus"], 4);
        assert_eq!(resources["memory_mib"], 4096);
        assert_eq!(resources["graphics"], expected);
        let manifest = read_manifest(&state.join("vms/desk")).unwrap();
        assert_eq!(manifest["resources"]["graphics"], expected);
    }
    let bad = ["modify", "desk", "--graphics", "sometimes"];
    assert!(parse(bad.into_iter().map(String::from), false).is_err());
}

#[test]
fn modify_patches_manifest_resources() {
    let _guard = crate::test_env::lock();
    let state = temp_state();
    write_bundle_with_resources(&state, "web", 2, 1024);
    std::env::set_var("VZCTL_STATE_DIR", &state);
    let socket = state.join("vz.sock");
    let envelope = modify_vm("web", Some(4), Some(2048), None, &socket).unwrap();
    assert_eq!(envelope["command"], "vm.modify");
    assert_eq!(envelope["status"], "ok");
    assert_eq!(envelope["vm"]["resources"]["cpus"], 4);
    assert_eq!(envelope["vm"]["resources"]["memory_mib"], 2048);
    assert_eq!(envelope["restart_required"], false);
    assert_eq!(envelope["live"], false);

    let manifest: Value =
        serde_json::from_str(&fs::read_to_string(state.join("vms/web/vm.json")).unwrap()).unwrap();
    assert_eq!(manifest["resources"]["cpus"], 4);
    assert_eq!(manifest["resources"]["memory_mib"], 2048);

    let expected: Value =
        serde_json::from_str(include_str!("../../tests/golden/vm-modify.json")).unwrap();
    assert_eq!(envelope["apiVersion"], expected["apiVersion"]);
    assert_eq!(envelope["command"], expected["command"]);
    assert_eq!(envelope["status"], expected["status"]);
    assert_eq!(envelope["exit_code"], expected["exit_code"]);
    assert_eq!(envelope["vm"]["resources"], expected["vm"]["resources"]);
    assert_eq!(envelope["live"], expected["live"]);
    assert_eq!(envelope["restart_required"], expected["restart_required"]);
    std::env::remove_var("VZCTL_STATE_DIR");
}

#[test]
fn display_forwards_only_the_project_vm_id_to_its_helper() {
    let args = ["display", "lab/desk", "--format", "json"];
    let options = parse(args.into_iter().map(String::from), false).unwrap();
    assert_eq!(options.format, Format::Json);
    let display = |reply: Value| {
        let state = tempfile::tempdir().unwrap();
        let socket = state.path().join("vz.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut line = String::new();
            BufReader::new(&stream).read_line(&mut line).unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(request["method"], "vm.display.open");
            assert_eq!(request["params"], json!({"vm_id":"lab/desk"}));
            writeln!(stream, "{}", json!({"id":request["id"], "result":reply})).unwrap();
        });
        let result = execute(&options, &socket);
        server.join().unwrap();
        result
    };
    let result = display(json!({"opened":true,"vm_id":"lab/desk"})).unwrap();
    assert_eq!(result["command"], "vm.display");
    assert_eq!(result["display"]["opened"], true);
    assert_eq!(result["summary"]["vm_id"], "lab/desk");
    for reply in [
        json!({"opened":false, "vm_id":"lab/desk"}),
        json!({"opened":true, "vm_id":"other/desk"}),
    ] {
        assert_eq!(display(reply).unwrap_err().code, EXIT_OPERATION);
    }
    assert!(parse(["display", "../desk"].into_iter().map(String::from), false).is_err());
}

#[test]
fn list_merges_disk_and_runtime() {
    let _guard = crate::test_env::lock();
    let state = temp_state();
    write_bundle(&state, "web", &[]);
    write_bundle(&state, "db", &["router"]);
    let socket = state.join("vz.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let server = thread::spawn(move || {
        for expected in ["vm.list", "net.list"] {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = String::new();
            BufReader::new(stream.try_clone().unwrap())
                .read_line(&mut request)
                .unwrap();
            assert!(request.contains(expected), "{request} missing {expected}");
            let body = if expected == "vm.list" {
                json!({
                    "jsonrpc": "2.0",
                    "result": [{
                        "vm_id": "web",
                        "state": "running",
                        "graphics": true,
                        "pid": 4242,
                        "bundle": "/state/vms/web",
                        "updated_at": "2026-01-01T00:00:00Z",
                    }],
                    "id": 1,
                })
            } else {
                json!({
                    "jsonrpc": "2.0",
                    "result": {
                        "networks": [],
                        "attachments": [{
                            "vm_id": "web",
                            "network": "lan",
                            "ip": "10.70.0.10",
                        }],
                    },
                    "id": 1,
                })
            };
            writeln!(stream, "{body}").unwrap();
        }
    });

    std::env::set_var("VZCTL_STATE_DIR", &state);
    let envelope = list_vms("vm.list", &socket).unwrap();
    std::env::remove_var("VZCTL_STATE_DIR");
    server.join().unwrap();
    fs::remove_dir_all(&state).unwrap();

    assert_eq!(envelope["status"], "ok");
    assert_eq!(envelope["summary"]["vms"], 2);
    assert_eq!(envelope["summary"]["running"], 1);
    let web = envelope["vms"]
        .as_array()
        .unwrap()
        .iter()
        .find(|vm| vm["id"] == "web")
        .unwrap();
    assert_eq!(web["state"], "running");
    assert_eq!(web["graphics"], true);
    assert_eq!(web["pid"], 4242);
    assert_eq!(web["ips"], json!(["10.70.0.10"]));
    assert_eq!(
        web["networks"],
        json!([{ "name": "lan", "ip": "10.70.0.10" }])
    );
    let db = envelope["vms"]
        .as_array()
        .unwrap()
        .iter()
        .find(|vm| vm["id"] == "db")
        .unwrap();
    assert_eq!(db["state"], "stopped");
    assert_eq!(db["graphics"], false);
    assert_eq!(db["roles"], json!(["router"]));
}

#[test]
fn delete_rejects_missing_or_ambiguous_instance_conditions() {
    for args in [
        vec!["web", "--instance-id"],
        vec!["web", "--instance-id", ""],
        vec!["web", "--instance-id", " "],
        vec!["web", "--instance-id", "--force"],
        vec!["web", "--instance-id", "old", "--instance-id", "new"],
    ] {
        let failure = parse_delete(args.into_iter().map(String::from).collect()).unwrap_err();
        assert_eq!(failure.code, EXIT_USAGE);
    }
}

#[test]
fn start_stop_delete_roundtrip_with_mock_supervisor() {
    let _guard = crate::test_env::lock();
    let state = temp_state();
    write_bundle(&state, "web", &[]);
    let socket = state.join("vz.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let server = thread::spawn(move || {
        let respond = |stream: &mut std::os::unix::net::UnixStream| {
            let mut request = String::new();
            BufReader::new(stream.try_clone().unwrap())
                .read_line(&mut request)
                .unwrap();
            let request: Value = serde_json::from_str(&request).unwrap();
            let method = request["method"].as_str().unwrap();
            let body = match method {
                "vm.start" => json!({
                    "jsonrpc": "2.0",
                    "result": {
                        "vm_id": "web",
                        "state": "starting",
                        "pid": 99,
                        "bundle": request["params"]["bundle"],
                    },
                    "id": 1,
                }),
                "vm.stop" => json!({
                    "jsonrpc": "2.0",
                    "result": {"vm_id": "web", "state": "stopped"},
                    "id": 1,
                }),
                "vm.list" => json!({
                    "jsonrpc": "2.0",
                    "result": [],
                    "id": 1,
                }),
                "vm.purge" => json!({
                    "jsonrpc": "2.0",
                    "result": {
                        "vm_id": "web",
                        "purged": true,
                        "detached_networks": ["lan"],
                        "ports_removed": 0,
                    },
                    "id": 1,
                }),
                "net.list" => json!({
                    "jsonrpc": "2.0",
                    "result": {
                        "networks": [],
                        "attachments": [{
                            "vm_id": "web",
                            "network": "lan",
                        }],
                    },
                    "id": 1,
                }),
                "net.detach" => json!({
                    "jsonrpc": "2.0",
                    "result": {"vm_id": "web", "network": "lan"},
                    "id": 1,
                }),
                other => panic!("unexpected method {other}"),
            };
            writeln!(stream, "{body}").unwrap();
        };

        // start
        let (mut stream, _) = listener.accept().unwrap();
        respond(&mut stream);
        // stop + wait list
        let (mut stream, _) = listener.accept().unwrap();
        respond(&mut stream);
        let (mut stream, _) = listener.accept().unwrap();
        respond(&mut stream);
        // delete: vm.purge
        let (mut stream, _) = listener.accept().unwrap();
        respond(&mut stream);
    });

    std::env::set_var("VZCTL_STATE_DIR", &state);
    let started = start_vm("web", &socket).unwrap();
    assert_eq!(started["vm"]["state"], "starting");
    assert_eq!(started["vm"]["pid"], 99);

    let stopped = stop_vm("web", true, &socket).unwrap();
    assert_eq!(stopped["vm"]["state"], "stopped");

    let deleted = delete_vm("web", false, None, &socket).unwrap();
    assert_eq!(deleted["vm"]["deleted"], true);
    assert_eq!(deleted["vm"]["detached_networks"], json!(["lan"]));
    assert_eq!(deleted["vm"]["purged_runtime"], true);
    assert!(!state.join("vms/web").exists());
    std::env::remove_var("VZCTL_STATE_DIR");
    server.join().unwrap();
    fs::remove_dir_all(&state).unwrap();
}

#[test]
fn force_delete_cleans_orphan_without_bundle() {
    let _guard = crate::test_env::lock();
    let state = temp_state();
    let socket = state.join("vz.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let server = thread::spawn(move || {
        let respond = |stream: &mut std::os::unix::net::UnixStream| {
            let mut request = String::new();
            BufReader::new(stream.try_clone().unwrap())
                .read_line(&mut request)
                .unwrap();
            let request: Value = serde_json::from_str(&request).unwrap();
            let method = request["method"].as_str().unwrap();
            let body = match method {
                "vm.purge" => json!({
                    "jsonrpc": "2.0",
                    "result": {
                        "vm_id": "mos",
                        "purged": true,
                        "detached_networks": ["lan"],
                        "ports_removed": 1,
                    },
                    "id": 1,
                }),
                other => panic!("unexpected method {other}"),
            };
            writeln!(stream, "{body}").unwrap();
        };
        let (mut stream, _) = listener.accept().unwrap();
        respond(&mut stream);
    });

    std::env::set_var("VZCTL_STATE_DIR", &state);
    assert!(!state.join("vms/mos").exists());
    let missing = delete_vm("mos", false, None, &socket).unwrap_err();
    assert_eq!(missing.code, EXIT_INVALID_INPUT);

    let deleted = delete_vm("mos", true, None, &socket).unwrap();
    assert_eq!(deleted["vm"]["deleted"], true);
    assert_eq!(deleted["vm"]["purged_bundle"], false);
    assert_eq!(deleted["vm"]["purged_runtime"], true);
    assert_eq!(deleted["vm"]["detached_networks"], json!(["lan"]));
    assert_eq!(deleted["vm"]["ports_removed"], 1);
    std::env::remove_var("VZCTL_STATE_DIR");
    server.join().unwrap();
    fs::remove_dir_all(&state).unwrap();
}

#[test]
fn console_detach_sequence_is_ctrl_p_ctrl_q() {
    let mut state = ConsoleDetachState::default();
    let mut forward = Vec::new();
    assert!(!consume_console_stdin(&mut state, b"hi", &mut forward));
    assert_eq!(forward, b"hi");
    assert!(!state.saw_ctrl_p);

    forward.clear();
    assert!(!consume_console_stdin(
        &mut state,
        &[CONSOLE_CTRL_P],
        &mut forward
    ));
    assert!(forward.is_empty());
    assert!(state.saw_ctrl_p);

    assert!(consume_console_stdin(
        &mut state,
        &[CONSOLE_CTRL_Q],
        &mut forward
    ));
    assert!(forward.is_empty());

    // Literal Ctrl-P: press it twice.
    state = ConsoleDetachState::default();
    forward.clear();
    assert!(!consume_console_stdin(
        &mut state,
        &[CONSOLE_CTRL_P, CONSOLE_CTRL_P, b'x'],
        &mut forward
    ));
    assert_eq!(forward, &[CONSOLE_CTRL_P, b'x']);
    assert!(!state.saw_ctrl_p);

    // Ctrl-C stays a guest keystroke.
    state = ConsoleDetachState::default();
    forward.clear();
    assert!(!consume_console_stdin(&mut state, &[0x03], &mut forward));
    assert_eq!(forward, &[0x03]);
}

#[test]
fn exec_parses_interactive_tty_flags() {
    let options = parse(
        [
            "exec".into(),
            "web".into(),
            "-it".into(),
            "--".into(),
            "bash".into(),
        ]
        .into_iter(),
        false,
    )
    .unwrap();
    assert_eq!(
        options.operation,
        Operation::Exec {
            id: "web".into(),
            cmd: vec!["bash".into()],
            cwd: None,
            env: BTreeMap::new(),
            timeout_ms: 30_000,
            tty: true,
        }
    );
    let err = parse(
        ["exec".into(), "web".into(), "-i".into(), "bash".into()].into_iter(),
        false,
    )
    .unwrap_err();
    assert_eq!(err.code, EXIT_INVALID_INPUT);
}

#[test]
fn parse_logs_and_redact() {
    let options = parse(
        [
            "logs".into(),
            "web".into(),
            "--tail".into(),
            "10".into(),
            "--format".into(),
            "json".into(),
        ]
        .into_iter(),
        false,
    )
    .unwrap();
    assert_eq!(
        options.operation,
        Operation::Logs {
            id: "web".into(),
            follow: false,
            tail: 10,
            source: "serial".into(),
            list_sources: false,
            q: None,
            min_level: None,
            group_field: None,
            group_value: None,
            filters: vec![],
            restart: false,
            wait_service: Duration::ZERO,
        }
    );
    assert_eq!(options.format, Format::Json);

    let follow = parse(
        ["logs".into(), "web".into(), "-f".into()].into_iter(),
        false,
    )
    .unwrap();
    assert!(matches!(
        follow.operation,
        Operation::Logs { follow: true, .. }
    ));

    let err = parse(
        [
            "logs".into(),
            "web".into(),
            "-f".into(),
            "--format".into(),
            "json".into(),
        ]
        .into_iter(),
        false,
    )
    .unwrap_err();
    assert_eq!(err.code, EXIT_INVALID_INPUT);

    let filtered = parse(
        [
            "logs".into(),
            "web".into(),
            "--source".into(),
            "app".into(),
            "--q".into(),
            "error".into(),
            "--min-level".into(),
            "warn".into(),
            "--filter".into(),
            "msg=fail".into(),
        ]
        .into_iter(),
        false,
    )
    .unwrap();
    assert!(matches!(
        filtered.operation,
        Operation::Logs {
            source: ref name,
            q: Some(ref query),
            ..
        } if name == "app" && query == "error"
    ));

    let serial_filter = parse(
        ["logs".into(), "web".into(), "--q".into(), "error".into()].into_iter(),
        false,
    )
    .unwrap_err();
    assert_eq!(serial_filter.code, EXIT_INVALID_INPUT);

    let listed = parse(
        ["logs".into(), "web".into(), "--list-sources".into()].into_iter(),
        false,
    )
    .unwrap();
    assert!(matches!(
        listed.operation,
        Operation::Logs {
            list_sources: true,
            ..
        }
    ));

    let restart = parse(
        [
            "logs".into(),
            "web".into(),
            "--source".into(),
            "app".into(),
            "--restart".into(),
            "--wait-service".into(),
            "90".into(),
        ]
        .into_iter(),
        false,
    )
    .unwrap();
    assert!(matches!(
        restart.operation,
        Operation::Logs {
            restart: true,
            wait_service,
            source: ref name,
            ..
        } if name == "app" && wait_service == Duration::from_secs(90)
    ));

    let serial_restart = parse(
        ["logs".into(), "web".into(), "--restart".into()].into_iter(),
        false,
    )
    .unwrap_err();
    assert_eq!(serial_restart.code, EXIT_INVALID_INPUT);

    assert_eq!(redact_log_line("boot ok"), ("boot ok".into(), false));
    assert_eq!(
        redact_log_line("root_password: secret"),
        ("[redacted]".into(), true)
    );
    assert_eq!(
        redact_log_line("chpasswd: list"),
        ("[redacted]".into(), true)
    );
    let filters = [("msg".to_string(), "fail".to_string())];
    assert!(iwatch_logs_path(
        false,
        &LogQuery {
            tail: 50,
            q: Some("error"),
            min_level: Some("warn"),
            filters: &filters,
            ..LogQuery::default()
        },
    )
    .starts_with("/api/logs?limit=50&q=error&minLevel=warn&filter.msg=fail"));
    assert!(iwatch_logs_path(
        true,
        &LogQuery {
            tail: 400,
            ..LogQuery::default()
        }
    )
    .starts_with("/api/logs/sse?tail=400"));
}

#[test]
fn logs_reads_serial_tail() {
    let _guard = crate::test_env::lock();
    let state = temp_state();
    let logs = state.join("logs");
    fs::create_dir_all(&logs).unwrap();
    write_bundle(&state, "web", &[]);
    let path = logs.join(format!("{}.serial.log", state_file_component("web")));
    fs::write(&path, b"line1\npassword=secret\nline3 \xff\nline4\n").unwrap();

    std::env::set_var("VZCTL_STATE_DIR", &state);
    std::env::set_var("VZCTL_LOGS_DIR", &logs);
    let envelope = logs_vm(
        &LogsRequest {
            id: "web",
            source: "serial",
            follow: false,
            list_sources: false,
            restart: false,
            wait_service: Duration::ZERO,
            query: LogQuery {
                tail: 3,
                ..LogQuery::default()
            },
        },
        Path::new("/tmp/vzctl-missing.sock"),
    )
    .unwrap();
    std::env::remove_var("VZCTL_STATE_DIR");
    std::env::remove_var("VZCTL_LOGS_DIR");
    fs::remove_dir_all(&state).unwrap();

    assert_eq!(envelope["command"], "vm.logs");
    assert_eq!(envelope["status"], "ok");
    assert_eq!(
        envelope["lines"],
        json!(["[redacted]", "line3 \u{fffd}", "line4"])
    );
    assert_eq!(envelope["summary"]["redacted"], 1);
    assert_eq!(envelope["log"]["path"], path.display().to_string());
}

fn mux_frame(frame_type: u8, payload: &[u8]) -> Vec<u8> {
    let mut frame = vec![frame_type];
    frame.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    frame.extend_from_slice(payload);
    frame
}

#[test]
fn frame_reader_reassembles_frames_split_across_reads() {
    let mut bytes = mux_frame(MUX_STDOUT, b"hello");
    bytes.extend(mux_frame(MUX_STDOUT, b""));
    bytes.extend(mux_frame(MUX_EXIT, &7_i32.to_le_bytes()));
    let mut reader = FrameReader::default();
    let mut frames = Vec::new();
    // Byte-at-a-time is the worst case of a non-blocking socket.
    for byte in bytes {
        reader.push(&[byte]);
        while let Some(frame) = reader.next_frame().unwrap() {
            frames.push(frame);
        }
    }
    assert_eq!(
        frames,
        vec![
            (MUX_STDOUT, b"hello".to_vec()),
            (MUX_STDOUT, Vec::new()),
            (MUX_EXIT, 7_i32.to_le_bytes().to_vec()),
        ]
    );
}

#[test]
fn frame_reader_rejects_oversized_frames() {
    let mut reader = FrameReader::default();
    let mut header = vec![MUX_STDOUT];
    header.extend_from_slice(&(2_u32 * 1024 * 1024).to_le_bytes());
    reader.push(&header);
    assert!(reader.next_frame().is_err());
}

#[test]
fn mux_framing_writes_stdout_and_reports_exit() {
    let mut framing = Framing::Mux(FrameReader::default());
    let mut stdout = Vec::new();
    let mut bytes = mux_frame(MUX_STDOUT, b"out");
    bytes.extend(mux_frame(MUX_EXIT, &300_i32.to_le_bytes()));
    let (first, rest) = bytes.split_at(4);
    assert_eq!(framing.on_output(first, &mut stdout).unwrap(), None);
    assert_eq!(framing.on_output(rest, &mut stdout).unwrap(), Some(255));
    assert_eq!(stdout, b"out");
    assert!(
        framing.on_hangup().is_err(),
        "hangup without exit is an error"
    );
    assert_eq!(Framing::Raw.on_hangup().unwrap(), 0);
}

#[test]
fn mux_framing_rejects_unknown_frames() {
    let mut framing = Framing::Mux(FrameReader::default());
    let mut stdout = Vec::new();
    assert!(framing
        .on_output(&mux_frame(0x7f, b"?"), &mut stdout)
        .is_err());
}

#[test]
fn raw_framing_passes_bytes_through() {
    let mut framing = Framing::Raw;
    let mut stdout = Vec::new();
    assert_eq!(
        framing.on_output(b"\x1b[0mlogin:", &mut stdout).unwrap(),
        None
    );
    assert_eq!(stdout, b"\x1b[0mlogin:");
}

#[test]
fn mux_frames_written_on_nonblocking_socket_arrive_intact() {
    use std::io::Read;
    let (mut writer, mut reader) = UnixStream::pair().unwrap();
    writer.set_nonblocking(true).unwrap();
    let payload = vec![b'x'; 512 * 1024];
    let sender = thread::spawn(move || {
        write_mux_frame(&mut writer, MUX_STDIN, &payload).unwrap();
        write_mux_frame(&mut writer, MUX_STDIN_EOF, &[]).unwrap();
    });
    let mut received = Vec::new();
    reader.read_to_end(&mut received).unwrap();
    sender.join().unwrap();
    let mut frames = FrameReader::default();
    frames.push(&received);
    let (frame_type, data) = frames.next_frame().unwrap().unwrap();
    assert_eq!(frame_type, MUX_STDIN);
    assert_eq!(data.len(), 512 * 1024);
    assert_eq!(
        frames.next_frame().unwrap(),
        Some((MUX_STDIN_EOF, Vec::new()))
    );
}

/// Runs `args` against a supervisor that answers one connection per reply, in
/// order, and asserts the requested methods.
fn run_with_supervisor(args: &[&str], replies: Vec<(&str, Value)>) -> Result<Value, Failure> {
    let state = tempfile::tempdir().unwrap();
    let socket = state.path().join("vz.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let options = parse(args.iter().map(|arg| arg.to_string()), false).unwrap();
    thread::scope(|scope| {
        let server = scope.spawn(move || {
            for (method, reply) in replies {
                let (mut stream, _) = listener.accept().unwrap();
                let mut line = String::new();
                BufReader::new(&stream).read_line(&mut line).unwrap();
                let request: Value = serde_json::from_str(&line).unwrap();
                assert_eq!(request["method"], method);
                let mut response = reply;
                response["id"] = request["id"].clone();
                writeln!(stream, "{response}").unwrap();
            }
        });
        let result = execute(&options, &socket);
        server.join().unwrap();
        result
    })
}

fn agent_error(message: &str) -> Value {
    json!({ "error": { "code": -32000, "message": message } })
}

#[test]
fn exec_reports_agent_failures_as_guest_errors() {
    let failure = run_with_supervisor(
        &["exec", "web", "--", "true"],
        vec![("vm.exec", agent_error("guest agent connection lost"))],
    )
    .unwrap_err();
    assert_eq!(failure.code, EXIT_GUEST);

    let options = parse(["exec", "web", "true"].map(String::from).into_iter(), false).unwrap();
    let failure = execute(&options, Path::new("/tmp/vzctl-missing.sock")).unwrap_err();
    assert_eq!(failure.code, EXIT_SUPERVISOR);
}

#[test]
fn failed_unit_control_is_reported_and_not_repeated_via_exec() {
    let failure = run_with_supervisor(
        &["services", "web", "restart", "app.service"],
        vec![
            (
                "vm.agent.systemd.status",
                json!({ "result": { "available": true, "version": "257" } }),
            ),
            (
                "vm.agent.systemd.control",
                agent_error("app.service: start limit hit"),
            ),
        ],
    )
    .unwrap_err();
    assert_eq!(failure.code, EXIT_GUEST);
    assert!(failure.message.contains("start limit hit"));
}

#[test]
fn unit_control_uses_systemctl_when_the_agent_lacks_systemd_support() {
    let envelope = run_with_supervisor(
        &["services", "web", "stop", "app.service"],
        vec![
            ("vm.agent.systemd.status", agent_error("unknown method")),
            (
                "vm.exec",
                json!({ "result": { "exit": 0, "stdout": "", "stderr": "", "truncated": false } }),
            ),
        ],
    )
    .unwrap();
    assert_eq!(
        envelope["services"]["cmd"],
        json!(["sudo", "-n", "systemctl", "stop", "app.service"])
    );
    assert_eq!(envelope["systemd"]["available"], true);
}

#[test]
fn guest_logs_fail_on_error_status_and_invalid_body() {
    let read = |status: u16, body: &str| {
        let body = base64::Engine::encode(&base64::engine::general_purpose::STANDARD, body);
        run_with_supervisor(
            &["logs", "web", "--source", "app", "--format", "json"],
            vec![(
                "vm.agent.services.http",
                json!({ "result": { "status": status, "body_b64": body } }),
            )],
        )
    };
    assert_eq!(
        read(200, r#"{"lines":["ok"]}"#).unwrap()["lines"],
        json!(["ok"])
    );
    let failure = read(502, "upstream down").unwrap_err();
    assert_eq!(failure.code, EXIT_GUEST);
    assert!(failure.message.contains("HTTP 502): upstream down"));
    assert_eq!(read(200, "<html>").unwrap_err().code, EXIT_GUEST);
}

#[test]
fn dropped_bundle_lock_is_free_although_a_duplicate_descriptor_lives_on() {
    let _env = crate::test_env::lock();
    let state = tempfile::tempdir().unwrap();
    let previous = std::env::var_os("VZCTL_STATE_DIR");
    std::env::set_var("VZCTL_STATE_DIR", state.path());
    let lock = lock_bundle("lab/web").unwrap();
    let inherited = lock.duplicates();
    drop(lock);
    let again = lock_bundle("lab/web");
    match previous {
        Some(path) => std::env::set_var("VZCTL_STATE_DIR", path),
        None => std::env::remove_var("VZCTL_STATE_DIR"),
    }
    assert_eq!(inherited.len(), 2);
    again.unwrap();
}
