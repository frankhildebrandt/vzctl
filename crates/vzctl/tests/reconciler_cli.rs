use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::process::Command;
use std::thread;
use std::time::{SystemTime, UNIX_EPOCH};

fn fixture() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/validate/valid-full.yaml")
}

fn state_directory() -> PathBuf {
    static NEXT_FIXTURE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let fixture = NEXT_FIXTURE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let path = PathBuf::from("/private/tmp")
        .join(format!("vzrc-{}-{fixture}-{nonce}", std::process::id()));
    fs::create_dir_all(&path).unwrap();
    path
}

fn container_plan(actual_vm: Value, with_binding: bool) -> Value {
    workload_plan(
        actual_vm,
        json!({"proof":{"image":"python:3.12-slim"}}),
        with_binding,
    )
}

fn workload_plan(actual_vm: Value, desired_containers: Value, with_binding: bool) -> Value {
    let state = state_directory();
    let source = fs::read_to_string(
        PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/validate/valid-docker-containers.yaml"),
    )
    .unwrap();
    let mut config: Value = serde_yaml::from_str(&source).unwrap();
    config["spec"]["vms"]["docker"]["composeFiles"] = json!([]);
    config["spec"]["vms"]["docker"]["containers"] = desired_containers;
    if with_binding {
        fs::write(state.join("admin.txt"), "synthetic-offline-test-password").unwrap();
        config["spec"]["serviceProviders"] = json!({"database":{
            "kind":"postgres","via":"docker","endpoint":"127.0.0.1:5432",
            "advertiseEndpoint":"10.90.0.10:5432",
            "adminUser":"postgres","passwordFile":"admin.txt"
        }});
        config["spec"]["serviceClaims"] = json!({"db":{
            "kind":"postgres","provider":"database","database":"proof",
            "consumers":[{"container":"docker/proof"}]
        }});
    }
    fs::write(
        state.join("hypernetwork.config.yaml"),
        serde_json::to_vec(&config).unwrap(),
    )
    .unwrap();
    let listener = UnixListener::bind(state.join("vz.sock")).unwrap();
    let server = thread::spawn(move || {
        for method in ["stack.inspect", "net.list"] {
            let (mut stream, _) = listener.accept().unwrap();
            let mut line = String::new();
            BufReader::new(&stream).read_line(&mut line).unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(request["method"], method);
            let result = if method == "stack.inspect" {
                json!({"resources":[{
                    "kind":"vm","name":"docker-containers/docker","state":"running",
                    "labels":{"project":"docker-containers","stack_id":"docker-containers:docker-containers",
                        "spec":serde_json::to_string(&actual_vm).unwrap()}
                }],"journal":null,"lease":null})
            } else {
                json!({"networks":[],"attachments":[]})
            };
            writeln!(stream, "{}", json!({"id":1,"result":result})).unwrap();
        }
    });
    let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["plan", "-C"])
        .arg(&state)
        .args(["--format", "json"])
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    server.join().unwrap();
    fs::remove_dir_all(state).unwrap();
    assert!(output.status.success(), "{output:?}");
    assert!(output.stderr.is_empty(), "{output:?}");
    serde_json::from_slice(&output.stdout).unwrap()
}

fn bootstrapped_docker_vm() -> Value {
    json!({
        "from":"ubuntu-base","clone":"linked","disk":"40G","cpus":null,"memory":null,
        "networks":[{"name":"lan","ip":"10.90.0.10"},{"name":"containers","ip":"10.95.0.2"}],
        "cloudInit":null,"dependsOn":[],"roles":["docker","router"],"requires":[],
        "ports":[],"mounts":[],"composeFiles":[],"containers":{}
    })
}

fn action<'a>(envelope: &'a Value, kind: &str, name: &str) -> Option<&'a Value> {
    envelope["actions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|action| action["kind"] == kind && action["name"] == name)
}

fn vm_action(envelope: &Value) -> Option<&Value> {
    action(envelope, "vm", "docker-containers/docker")
}

#[test]
fn first_container_declaration_creates_workload_and_leaves_vm_alone() {
    let envelope = container_plan(bootstrapped_docker_vm(), false);
    assert!(vm_action(&envelope).is_none(), "{envelope}");
    let container = action(&envelope, "docker_container", "docker/proof").unwrap();
    assert_eq!(container["action"], "create");
    assert_eq!(container["breaking"], false, "{container}");
}

#[test]
fn first_binding_for_a_new_container_is_creation_not_breaking_recreation() {
    let envelope = container_plan(bootstrapped_docker_vm(), true);
    let action = envelope["actions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|action| action["kind"] == "container_binding")
        .unwrap();
    assert_eq!(action["name"], "docker/proof");
    assert_eq!(action["action"], "create", "{action}");
    assert_eq!(action["breaking"], false, "{action}");
    assert!(envelope["actions"]
        .as_array()
        .unwrap()
        .iter()
        .all(|action| action["breaking"] == false));
}

#[test]
fn legacy_container_changes_update_the_container_not_the_vm() {
    // Older state embeds containers in the VM spec.
    for previous in [
        json!({"image":"python:3.11-slim"}),
        json!({"image":"python:3.12-slim","env":{"MODE":"previous"}}),
        json!({"image":"python:3.12-slim","volumes":["/srv/previous:/data"]}),
    ] {
        let mut actual = bootstrapped_docker_vm();
        actual["containers"] = json!({"proof":previous});
        let envelope = container_plan(actual, false);
        assert!(vm_action(&envelope).is_none(), "{envelope}");
        let container = action(&envelope, "docker_container", "docker/proof").unwrap();
        assert_eq!(container["action"], "update", "{container}");
        assert_eq!(container["breaking"], false, "{container}");
    }
}

#[test]
fn unchanged_legacy_containers_plan_nothing() {
    let mut actual = bootstrapped_docker_vm();
    actual["containers"] = json!({"proof":{"image":"python:3.12-slim"}});
    let envelope = container_plan(actual, false);
    // The fixture state holds only the VM; other kinds are planned as missing.
    assert!(
        envelope["actions"]
            .as_array()
            .unwrap()
            .iter()
            .all(|action| !matches!(
                action["kind"].as_str(),
                Some("vm" | "docker_container" | "compose_project")
            )),
        "{envelope}"
    );
}

#[test]
fn adding_a_container_preserves_unchanged_existing_containers_without_vm_recreation() {
    let existing = json!({"redis":{"image":"redis:7-alpine","volumes":["/srv/redis:/data"]}});
    let mut actual = bootstrapped_docker_vm();
    actual["containers"] = existing.clone();
    let mut desired = existing;
    desired["proof"] = json!({"image":"python:3.12-slim"});
    let envelope = workload_plan(actual, desired, true);
    assert!(envelope["actions"]
        .as_array()
        .unwrap()
        .iter()
        .all(|action| action["breaking"] == false));
}

#[test]
fn first_binding_for_existing_or_unknown_consumer_still_requires_recreation() {
    let mut declared = bootstrapped_docker_vm();
    declared["containers"] = json!({"proof":{"image":"python:3.12-slim"}});
    let mut compose = bootstrapped_docker_vm();
    compose["composeFiles"] = json!(["previous-compose.yaml"]);
    for actual in [declared, compose, json!({"legacy":"unknown"})] {
        let envelope = container_plan(actual, true);
        let action = envelope["actions"]
            .as_array()
            .unwrap()
            .iter()
            .find(|action| action["kind"] == "container_binding")
            .unwrap();
        assert_eq!(action["action"], "recreate", "{action}");
        assert_eq!(action["breaking"], true, "{action}");
    }
}

#[test]
fn new_container_never_masks_hardware_network_disk_or_boot_changes() {
    for (field, value) in [
        ("disk", json!("80G")),
        ("cpus", json!(4)),
        ("memory", json!("8Gi")),
        ("from", json!("previous-base")),
        ("roles", json!(["docker"])),
        ("cloudInit", json!("previous-cloud-init.yaml")),
        ("networks", json!([{"name":"lan","ip":"10.90.0.11"}])),
    ] {
        let mut actual = bootstrapped_docker_vm();
        actual[field] = value;
        let envelope = container_plan(actual, false);
        let action = vm_action(&envelope).unwrap();
        assert_eq!(action["breaking"], true, "{field}: {action}");
    }
}

#[test]
fn removed_legacy_workloads_are_deleted_without_touching_the_vm() {
    let mut actual = bootstrapped_docker_vm();
    actual["containers"] = json!({"previous":{"image":"redis:7-alpine"}});
    actual["composeFiles"] = json!(["previous-compose.yaml"]);
    let envelope = container_plan(actual, false);
    assert!(vm_action(&envelope).is_none(), "{envelope}");
    for (kind, name) in [
        ("docker_container", "docker/previous"),
        ("compose_project", "docker/docker-previous-compose"),
    ] {
        let removal = action(&envelope, kind, name).unwrap();
        assert_eq!(removal["action"], "delete", "{removal}");
        assert_eq!(removal["breaking"], false, "{removal}");
    }
}

/// Answers the two read-only RPCs of `plan`; `journal` is the incomplete journal.
fn serve_plan_rpcs(state: &std::path::Path, journal: Value) -> thread::JoinHandle<()> {
    let listener = UnixListener::bind(state.join("vz.sock")).unwrap();
    thread::spawn(move || {
        for method in ["stack.inspect", "net.list"] {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = String::new();
            BufReader::new(stream.try_clone().unwrap())
                .read_line(&mut request)
                .unwrap();
            let request: Value = serde_json::from_str(&request).unwrap();
            assert_eq!(request["method"], method);
            let result = if method == "stack.inspect" {
                json!({"resources": [], "journal": journal, "lease": null})
            } else {
                json!({"networks": [], "attachments": []})
            };
            writeln!(
                stream,
                "{}",
                json!({"jsonrpc": "2.0", "result": result, "id": 1})
            )
            .unwrap();
        }
    })
}

#[test]
fn plan_uses_cli_v1_envelope_and_is_read_only() {
    let state = state_directory();
    let server = serve_plan_rpcs(&state, Value::Null);

    let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["plan", "-C"])
        .arg(fixture())
        .args(["--format", "json"])
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    server.join().unwrap();
    fs::remove_dir_all(&state).unwrap();

    assert!(output.status.success(), "{output:?}");
    assert!(output.stderr.is_empty(), "{output:?}");
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(envelope["apiVersion"], "vzctl.dev/v1");
    assert_eq!(envelope["command"], "plan");
    assert_eq!(envelope["status"], "ok");
    let actions = envelope["actions"].as_array().unwrap();
    assert_eq!(envelope["summary"]["actions"], actions.len());
    for kind in [
        "vm",
        "network",
        "dns",
        "image",
        "route",
        "policy",
        "resilience",
        "observability",
    ] {
        assert!(
            actions.iter().any(|action| action["kind"] == kind),
            "missing {kind}"
        );
    }
    assert_eq!(envelope["actions"][0]["action"], "create");
}

#[test]
fn plan_reports_a_stale_incomplete_journal_as_not_resumable() {
    let state = state_directory();
    let server = serve_plan_rpcs(
        &state,
        json!({
            "id": "433a912c", "stack_id": "x", "generation": 99, "step": "ensure_ca_rollout",
            "status": "failed", "error": "No space left on device",
            "payload": r#"{"desired_hash":"outdated","mode":"apply","purge":false}"#,
            "created_at": "2026-12-09T08:02:57Z", "updated_at": "2026-12-09T08:03:27Z"
        }),
    );
    let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["plan", "-C"])
        .arg(fixture())
        .args(["--format", "json"])
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    server.join().unwrap();
    fs::remove_dir_all(&state).unwrap();

    assert!(output.status.success(), "{output:?}");
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    let journal = &envelope["journal"];
    assert_eq!(journal["id"], "433a912c");
    assert_eq!(journal["step"], "ensure_ca_rollout");
    assert_eq!(journal["error"], "No space left on device");
    assert_eq!(journal["resumable"], false);
}

#[test]
fn plan_rejects_foreign_network_overlap_without_mutating_rpc() {
    let state = state_directory();
    let listener = UnixListener::bind(state.join("vz.sock")).unwrap();
    let server = thread::spawn(move || {
        for method in ["stack.inspect", "net.list"] {
            let (mut stream, _) = listener.accept().unwrap();
            let mut line = String::new();
            BufReader::new(&stream).read_line(&mut line).unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(request["method"], method);
            let result = if method == "stack.inspect" {
                json!({"resources": [], "journal": null, "lease": null})
            } else {
                json!({"networks":[{"name":"foreign","project":"other","cidr":"10.80.0.0/24"}]})
            };
            writeln!(stream, "{}", json!({"id":1,"result":result})).unwrap();
        }
    });
    let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["plan", "-C"])
        .arg(fixture())
        .args(["--format", "json"])
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    server.join().unwrap();
    fs::remove_dir_all(state).unwrap();
    assert_eq!(output.status.code(), Some(3));
    let result: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["status"], "fail");
    assert!(result["summary"]["message"]
        .as_str()
        .unwrap()
        .contains("overlaps"));
}

#[test]
fn resume_rejects_a_different_journal_in_the_supervisor_response() {
    let state = state_directory();
    let listener = UnixListener::bind(state.join("vz.sock")).unwrap();
    let server = thread::spawn(move || {
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            let mut line = String::new();
            BufReader::new(&stream).read_line(&mut line).unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            let method = request["method"].as_str().unwrap();
            let result = match method {
                "stack.inspect" => json!({"resources": [], "journal": {
                    "id": "original", "payload": r#"{"mode":"down","purge":false}"#
                }}),
                "stack.journal.resume" => {
                    assert_eq!(request["params"]["expected_journal_id"], "original");
                    json!({"id": "replacement", "step": "validate"})
                }
                other => panic!("unexpected RPC {other}"),
            };
            writeln!(stream, "{}", json!({"id":request["id"], "result":result})).unwrap();
            if method == "stack.journal.resume" {
                break;
            }
        }
    });
    let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["apply", "--resume", "--format", "json", "-C"])
        .arg(fixture())
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(5), "{output:?}");
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(envelope["summary"]["message"]
        .as_str()
        .unwrap()
        .contains("journal changed before resume"));
    server.join().unwrap();
    fs::remove_dir_all(state).unwrap();
}

fn run_recovery(
    args: &[&str],
    respond: impl FnMut(&Value) -> Value + Send + 'static,
) -> std::process::Output {
    run_recovery_with_format("json", args, respond)
}

fn run_recovery_with_format(
    format: &str,
    args: &[&str],
    mut respond: impl FnMut(&Value) -> Value + Send + 'static,
) -> std::process::Output {
    let state = state_directory();
    let socket = state.join("vz.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let server = thread::spawn(move || {
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            let mut line = String::new();
            if BufReader::new(&stream).read_line(&mut line).unwrap() == 0 {
                break;
            }
            let request: Value = serde_json::from_str(&line).unwrap();
            if request["method"] == "events.subscribe" {
                continue;
            }
            let mut response = respond(&request);
            response["id"] = request["id"].clone();
            writeln!(stream, "{response}").unwrap();
        }
    });
    let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .arg("apply")
        .args(args)
        .args(["--format", format, "-C"])
        .arg(fixture())
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    // Close the fixture after the last RPC, including early exits.
    drop(UnixStream::connect(socket));
    server.join().unwrap();
    fs::remove_dir_all(state).unwrap();
    output
}

#[test]
fn resumed_purge_reports_undeclared_local_vms_before_acquiring_a_lease() {
    let output = run_recovery(
        &["--resume", "--journal-id", "original"],
        |request| match request["method"].as_str().unwrap() {
            "stack.inspect" => json!({"result":{"resources":[{
                "kind":"vm","name":"edge-dmz/retired","state":"running","labels":{
                    "managed-by":"vzctl","project":"edge-dmz","stack_id":"edge-dmz:edge-dmz"
                }
            }],"journal":{"id":"original","payload":r#"{"mode":"down","purge":true}"#}}}),
            "vm.list" => json!({"result":[{"vm_id":"edge-dmz/retired","state":"running"}]}),
            "net.list" => json!({"result":{"networks":[],"attachments":[]}}),
            "port.list" => json!({"result":{"ports":[]}}),
            _ => panic!("unexpected RPC before the missing VM is resolved: {request}"),
        },
    );
    assert_eq!(output.status.code(), Some(3), "{output:?}");
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(envelope["summary"]["message"]
        .as_str()
        .unwrap()
        .contains("edge-dmz/retired"));
}

#[test]
fn resume_progress_and_begin_share_the_first_unpinned_inspection() {
    for (format, progress, purge, warn) in [
        ("human", "plain", true, true),
        ("human", "plain", false, false),
        ("human", "off", true, false),
        ("json", "plain", true, false),
        ("json", "off", true, false),
    ] {
        let mut inspected = false;
        let output = run_recovery_with_format(
            format,
            &["--resume", "--progress", progress],
            move |request| {
                if request["method"] == "stack.inspect" {
                    assert!(!inspected, "progress must not re-select the journal");
                    inspected = true;
                    return json!({"result":{"resources": [], "journal":{
                        "id":"first", "payload":json!({"mode":"down","purge":purge}).to_string()
                    }}});
                }
                if purge {
                    // This legacy journal has no bound targets. Refuse it before acquiring a lease.
                    return match request["method"].as_str().unwrap() {
                        "vm.list" => json!({"result":[]}),
                        "net.list" => json!({"result":{"networks":[],"attachments":[]}}),
                        "port.list" => json!({"result":{"ports":[]}}),
                        _ => panic!("unverified purge must not start"),
                    };
                }
                assert_eq!(request["method"], "stack.journal.resume");
                assert_eq!(request["params"]["expected_journal_id"], "first");
                json!({"error":{"code":5,"message":"journal replaced before begin"}})
            },
        );
        assert_eq!(output.status.code(), Some(5), "{output:?}");
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert_eq!(
            stderr.contains("down --purge permanently deletes VMs and their disks"),
            warn,
            "{output:?}"
        );
        if format == "json" {
            let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
            assert_eq!(envelope["exit_code"], 5);
        }
    }
}

#[test]
fn stale_recovery_rejects_replaced_or_closed_journals_before_mutating() {
    for operation in ["--resume", "--abort"] {
        for journal in [
            json!({"id":"replacement", "payload":r#"{"mode":"down","purge":true}"#}),
            Value::Null,
        ] {
            let output = run_recovery(&[operation, "--journal-id", "original"], move |request| {
                assert_eq!(request["method"], "stack.inspect");
                json!({"result":{"resources": [], "journal": journal}})
            });
            assert_eq!(output.status.code(), Some(5), "{output:?}");
            let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
            assert_eq!(envelope["exit_code"], 5);
            assert!(envelope["summary"]["message"]
                .as_str()
                .unwrap()
                .contains("journal changed"));
        }
    }
}

#[test]
fn older_supervisors_cannot_silently_drop_journal_preconditions() {
    for (flag, method) in [
        ("--resume", "stack.journal.resume"),
        ("--abort", "stack.journal.abort"),
    ] {
        let output = run_recovery(&[flag, "--journal-id", "original"], move |request| {
            if request["method"] == "stack.inspect" {
                return json!({"result":{"resources": [], "journal":{
                    "id":"original", "payload":r#"{"mode":"down","purge":false}"#
                }}});
            }
            assert_eq!(
                request["method"], method,
                "must never fall back to an unguarded operation"
            );
            json!({"error":{"code":-32601,"message":"Method not found"}})
        });
        assert_eq!(output.status.code(), Some(10), "{output:?}");
        assert!(String::from_utf8_lossy(&output.stdout).contains("Update vz-supervisor"));
    }
}

#[test]
fn pinned_recovery_passes_the_id_and_propagates_a_late_conflict() {
    for (flag, method) in [
        ("--resume", "stack.journal.resume"),
        ("--abort", "stack.journal.abort"),
    ] {
        let output = run_recovery(&[flag, "--journal-id", "original"], move |request| {
            if request["method"] == "stack.inspect" {
                return json!({"result":{"resources": [], "journal":{
                    "id":"original", "payload":r#"{"mode":"down","purge":false}"#
                }}});
            }
            assert_eq!(request["method"], method);
            assert_eq!(request["params"]["expected_journal_id"], "original");
            json!({"error":{"code":5, "message":"changed at transaction"}})
        });
        assert_eq!(output.status.code(), Some(5), "{output:?}");
        let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert!(envelope["summary"]["message"]
            .as_str()
            .unwrap()
            .contains("changed at transaction"));
    }
}

#[test]
fn pinned_abort_checks_the_supervisor_response_before_reporting_success() {
    for (returned, code) in [("original", 0), ("replacement", 5)] {
        let output = run_recovery(
            &[
                "--abort",
                "--journal-id",
                "original",
                "--reason",
                "superseded",
            ],
            move |request| {
                if request["method"] == "stack.inspect" {
                    return json!({"result":{"journal":{"id":"original"}}});
                }
                assert_eq!(request["method"], "stack.journal.abort");
                assert_eq!(request["params"]["expected_journal_id"], "original");
                assert_eq!(request["params"]["reason"], "superseded");
                json!({"result":{"id":returned, "status":"aborted"}})
            },
        );
        assert_eq!(output.status.code(), Some(code), "{output:?}");
    }
}

#[test]
fn declined_breaking_changes_only_abort_the_just_opened_journal() {
    let (sender, received) = std::sync::mpsc::channel();
    let output = run_recovery(&[], move |request| {
        match request["method"].as_str().unwrap() {
            "stack.inspect" => json!({"result":{"resources":[
            {"kind":"network", "name":"obsolete", "state":"active", "labels":{}}
        ], "journal":null}}),
            "net.list" => json!({"result":{"networks":[], "attachments":[]}}),
            "stack.begin" => json!({"result":{"id":"just-opened","step":"validate"}}),
            "stack.heartbeat" => json!({"result":{"renewed":true}}),
            "stack.abort" => {
                sender
                    .send(request["params"]["expected_journal_id"].clone())
                    .unwrap();
                json!({"result":{"id":"just-opened","status":"aborted"}})
            }
            other => panic!("unexpected RPC {other}"),
        }
    });
    assert_eq!(output.status.code(), Some(3), "{output:?}");
    assert_eq!(received.try_recv().unwrap(), "just-opened");
}

#[test]
fn legacy_abort_omits_the_optional_id() {
    let output = run_recovery(&["--abort", "--reason", "superseded"], |request| {
        assert_eq!(request["method"], "stack.abort");
        assert!(request["params"].get("expected_journal_id").is_none());
        assert_eq!(request["params"]["reason"], "superseded");
        json!({"result":{"id":"original", "status":"aborted"}})
    });
    assert!(output.status.success(), "{output:?}");
}

#[test]
fn apply_rejects_resume_and_abort_together_with_exit_three() {
    let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["apply", "--resume", "--abort", "--format", "json"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(3));
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(envelope["command"], "apply");
    assert_eq!(envelope["status"], "fail");
    assert_eq!(envelope["exit_code"], 3);
}

#[test]
fn a_shared_stack_is_refused_until_this_mac_has_a_name() {
    let state = state_directory();
    let source = fs::read_to_string(fixture()).unwrap();
    let mut config: Value = serde_yaml::from_str(&source).unwrap();
    config["spec"]["hosts"] = json!(["macbook"]);
    for vm in config["spec"]["vms"].as_object_mut().unwrap().values_mut() {
        vm["host"] = json!("macbook");
    }
    fs::write(
        state.join("hypernetwork.config.yaml"),
        serde_json::to_vec(&config).unwrap(),
    )
    .unwrap();
    let vzctl = |args: &[&str]| {
        let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
            .args(args)
            .args(["--format", "json"])
            .env("VZCTL_STATE_DIR", &state)
            .output()
            .unwrap();
        let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
        (output.status.code(), envelope)
    };
    let (code, status) = vzctl(&["cluster", "status"]);
    assert_eq!((code, &status["summary"]["name"]), (Some(0), &Value::Null));

    let server = serve_plan_rpcs(&state, Value::Null);
    let directory = state.to_str().unwrap();
    let (code, refused) = vzctl(&["plan", "-C", directory]);
    assert_eq!(code, Some(3), "{refused}");
    assert!(refused.to_string().contains("cluster init"), "{refused}");

    let (code, named) = vzctl(&["cluster", "init", "--name", "macbook"]);
    assert_eq!(
        (code, &named["summary"]["name"]),
        (Some(0), &json!("macbook"))
    );
    assert_eq!(vzctl(&["cluster", "init", "--name", "studio"]).0, Some(3));
    drop(server);
    fs::remove_dir_all(state).unwrap();
}
