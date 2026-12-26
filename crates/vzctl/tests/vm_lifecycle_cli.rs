use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::thread;
use std::time::{SystemTime, UNIX_EPOCH};

fn state_directory() -> PathBuf {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let seq = COUNTER.fetch_add(1, Ordering::Relaxed);
    let path = PathBuf::from("/private/tmp")
        .join(format!("vzctl-vm-cli-{}-{nonce}-{seq}", std::process::id()));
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

#[test]
fn vm_list_and_ps_use_cli_v1_envelope() {
    let state = state_directory();
    write_bundle(&state, "web", &[]);
    write_bundle(&state, "db", &["router"]);
    let socket = state.join("vz.sock");
    let web_bundle = state.join("vms/web").display().to_string();
    let listener = UnixListener::bind(&socket).unwrap();
    let server = thread::spawn(move || {
        for _ in 0..4 {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = String::new();
            BufReader::new(stream.try_clone().unwrap())
                .read_line(&mut request)
                .unwrap();
            let request: Value = serde_json::from_str(&request).unwrap();
            let body = match request["method"].as_str() {
                Some("vm.list") => json!({
                    "jsonrpc": "2.0",
                    "result": [{
                        "vm_id": "web",
                        "state": "running",
                        "pid": 4242,
                        "bundle": web_bundle,
                        "updated_at": "2026-01-01T00:00:00Z",
                    }],
                    "id": request["id"],
                }),
                Some("net.list") => json!({
                    "jsonrpc": "2.0",
                    "result": {
                        "networks": [{"name": "lan"}],
                        "attachments": [{
                            "vm_id": "web",
                            "network": "lan",
                            "ip": "10.70.0.10",
                        }],
                    },
                    "id": request["id"],
                }),
                other => panic!("unexpected method {other:?}"),
            };
            writeln!(stream, "{body}").unwrap();
        }
    });

    for (args, command, expected_vms) in [
        (vec!["vm", "list", "--format", "json"], "vm.list", 2usize),
        (vec!["ps", "--format", "json"], "ps", 2usize),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
            .args(&args)
            .env("VZCTL_STATE_DIR", &state)
            .output()
            .unwrap();
        assert!(output.status.success(), "{output:?}");
        let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(envelope["apiVersion"], "vzctl.dev/v1");
        assert_eq!(envelope["command"], command);
        assert_eq!(envelope["status"], "ok");
        assert_eq!(envelope["exit_code"], 0);
        assert_eq!(envelope["summary"]["vms"], expected_vms);
        assert_eq!(envelope["summary"]["running"], 1);
        let web = envelope["vms"]
            .as_array()
            .unwrap()
            .iter()
            .find(|vm| vm["id"] == "web")
            .unwrap();
        assert_eq!(web["state"], "running");
        assert_eq!(web["pid"], 4242);
        assert_eq!(web["ips"], json!(["10.70.0.10"]));
    }

    server.join().unwrap();
    fs::remove_dir_all(&state).unwrap();
}

#[test]
fn vm_start_stop_delete_roundtrip() {
    let state = state_directory();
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
                    "id": request["id"],
                }),
                "vm.stop" => json!({
                    "jsonrpc": "2.0",
                    "result": {"vm_id": "web", "state": "stopped"},
                    "id": request["id"],
                }),
                "vm.list" => json!({
                    "jsonrpc": "2.0",
                    "result": [],
                    "id": request["id"],
                }),
                "vm.purge" => json!({
                    "jsonrpc": "2.0",
                    "result": {
                        "vm_id": "web",
                        "purged": true,
                        "detached_networks": [],
                        "ports_removed": 0,
                    },
                    "id": request["id"],
                }),
                "net.list" => json!({
                    "jsonrpc": "2.0",
                    "result": {"networks": [], "attachments": []},
                    "id": request["id"],
                }),
                other => panic!("unexpected method {other}"),
            };
            writeln!(stream, "{body}").unwrap();
        };

        // start; stop + wait list; delete via vm.purge
        for _ in 0..4 {
            let (mut stream, _) = listener.accept().unwrap();
            respond(&mut stream);
        }
    });

    let start = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["vm", "start", "web", "--format", "json"])
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    assert!(start.status.success(), "{start:?}");
    let start_env: Value = serde_json::from_slice(&start.stdout).unwrap();
    assert_eq!(start_env["command"], "vm.start");
    assert_eq!(start_env["vm"]["state"], "starting");

    let stop = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["vm", "stop", "web", "--format", "json"])
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    assert!(stop.status.success(), "{stop:?}");
    let stop_env: Value = serde_json::from_slice(&stop.stdout).unwrap();
    assert_eq!(stop_env["command"], "vm.stop");
    assert_eq!(stop_env["vm"]["state"], "stopped");

    let delete = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["vm", "delete", "web", "--format", "json"])
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    assert!(delete.status.success(), "{delete:?}");
    let delete_env: Value = serde_json::from_slice(&delete.stdout).unwrap();
    assert_eq!(delete_env["command"], "vm.delete");
    assert_eq!(delete_env["vm"]["deleted"], true);
    assert_eq!(delete_env["vm"]["purged_runtime"], true);
    assert!(!state.join("vms/web").exists());

    server.join().unwrap();
    fs::remove_dir_all(&state).unwrap();
}

#[test]
fn forced_delete_does_not_treat_a_project_or_partial_directory_as_a_vm() {
    let state = state_directory();
    write_bundle(&state, "lab/web", &[]);
    let partial = state.join("vms/partial");
    fs::create_dir(&partial).unwrap();
    fs::write(partial.join("root.raw"), b"keep").unwrap();
    for id in ["lab", "partial"] {
        let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
            .args(["vm", "delete", id, "--force", "--format", "json"])
            .env("VZCTL_STATE_DIR", &state)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(3), "{output:?}");
        assert!(state.join("vms/lab/web/vm.json").is_file());
        assert_eq!(fs::read(partial.join("root.raw")).unwrap(), b"keep");
    }
    fs::remove_dir_all(state).unwrap();
}

#[test]
fn vm_delete_verifies_the_confirmed_instance_before_purge_and_external_disk_removal() {
    let state = state_directory();
    let id = "lab/web";
    let bundle = state.join("vms").join(id);
    let manifest = bundle.join("vm.json");
    let disk = state.join("volumes/AB-CD/disks/web.raw");
    let socket = UnixListener::bind(state.join("vz.sock")).unwrap();
    socket.set_nonblocking(true).unwrap();
    let delete = |instance: &str, force: bool, code: i32| {
        let mut command = Command::new(env!("CARGO_BIN_EXE_vzctl"));
        command.args([
            "vm",
            "delete",
            id,
            "--format",
            "json",
            "--instance-id",
            instance,
        ]);
        if force {
            command.arg("--force");
        }
        let output = command.env("VZCTL_STATE_DIR", &state).output().unwrap();
        assert_eq!(output.status.code(), Some(code), "{output:?}");
        let reply: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(reply["command"], "vm.delete");
        assert_eq!(reply["exit_code"], code);
    };

    delete("old", true, 3); // --force cannot bypass a missing bundle.
    write_bundle(&state, id, &[]);
    delete("old", true, 3); // Older bundle without identity.
    std::os::unix::fs::symlink(&disk, bundle.join("disk.raw")).unwrap();
    let mut current = json!({
        "managed-by": "vzctl", "vm_id": id, "identity": {"instance_id": "new"}
    });
    fs::write(&manifest, current.to_string()).unwrap();
    let lock = fs::File::open(state.join("vm-locks/lab%2Fweb.lock")).unwrap();
    lock.try_lock().unwrap();
    delete("old", false, 16); // Even a stale confirmation must first acquire the lock.
    lock.unlock().unwrap();
    delete("old", false, 3); // Check the instance before probing a missing volume.
    delete("new", false, 27);
    fs::create_dir_all(disk.parent().unwrap()).unwrap();
    fs::write(&disk, "replacement").unwrap();
    delete("old", true, 3);
    assert_eq!(fs::read_to_string(&disk).unwrap(), "replacement");
    assert_eq!(fs::read_to_string(&manifest).unwrap(), current.to_string());
    current["vm_id"] = json!("other/web");
    fs::write(&manifest, current.to_string()).unwrap();
    delete("new", true, 3);
    assert_eq!(
        socket.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );

    // Older manifests can omit vm_id. Their instance must still match.
    current.as_object_mut().unwrap().remove("vm_id");
    fs::write(&manifest, current.to_string()).unwrap();
    socket.set_nonblocking(false).unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = socket.accept().unwrap();
        let mut request = String::new();
        BufReader::new(&stream).read_line(&mut request).unwrap();
        let request: Value = serde_json::from_str(&request).unwrap();
        assert_eq!(request["method"], "vm.purge");
        assert_eq!(request["params"]["vm_id"], id);
        let reply = json!({"jsonrpc": "2.0", "id": request["id"], "result": {"purged": true}});
        writeln!(stream, "{reply}").unwrap();
    });
    delete("new", false, 0);
    server.join().unwrap();
    assert!(!bundle.exists());
    assert!(!disk.exists());
    fs::remove_dir_all(&state).unwrap();
}

#[test]
fn live_mount_uses_guest_exec_only_for_legacy_helpers() {
    let vm = "lab/host";
    for legacy in [false, true] {
        let state = state_directory();
        write_bundle(&state, vm, &[]);
        let listener = UnixListener::bind(state.join("vz.sock")).unwrap();
        let server = thread::spawn(move || {
            let mut methods = vec!["vm.list", "vm.mount.add"];
            if legacy {
                methods.push("vm.exec");
            }
            for method in methods {
                let (mut stream, _) = listener.accept().unwrap();
                let mut line = String::new();
                BufReader::new(&stream).read_line(&mut line).unwrap();
                let request: Value = serde_json::from_str(&line).unwrap();
                assert_eq!(request["method"], method);
                let mut reply = json!({"jsonrpc": "2.0", "id": request["id"]});
                match method {
                    "vm.list" => reply["result"] = json!([{"vm_id": vm, "state": "running"}]),
                    "vm.mount.add" if legacy => {
                        reply["error"] =
                            json!({"code": -32601, "message": "unsupported method fs.mount"});
                    }
                    "vm.mount.add" => reply["result"] = json!({"mounts": []}),
                    "vm.exec" => {
                        assert_eq!(request["params"]["vm_id"], vm);
                        assert_eq!(
                            request["params"]["cmd"],
                            json!([
                                "sudo",
                                "-n",
                                "/usr/local/lib/vzctl/virtiofs-bind",
                                "mount",
                                "share",
                                "/srv/test",
                                "ro"
                            ])
                        );
                        reply["result"] = json!({"exit": 0, "stdout": "", "stderr": ""});
                    }
                    _ => unreachable!(),
                }
                writeln!(stream, "{reply}").unwrap();
            }
        });
        let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
            .args(["vm", "mount", vm, "--source"])
            .arg(&state)
            .args([
                "--target",
                "/srv/test",
                "--tag",
                "share",
                "--ro",
                "--format",
                "json",
            ])
            .env("VZCTL_STATE_DIR", &state)
            .output()
            .unwrap();
        assert!(output.status.success(), "{output:?}");
        let result: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(result["live"], true);
        server.join().unwrap();
        fs::remove_dir_all(&state).unwrap();
    }
}

#[test]
fn vm_start_missing_bundle_exits_three() {
    let state = state_directory();
    let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["vm", "start", "missing", "--format", "json"])
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(3));
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(envelope["command"], "vm.start");
    assert_eq!(envelope["status"], "fail");
    assert_eq!(envelope["exit_code"], 3);
    fs::remove_dir_all(&state).unwrap();
}

#[test]
fn vm_exec_inspect_services_and_guest_ps() {
    let state = state_directory();
    write_bundle(&state, "web", &[]);
    let socket = state.join("vz.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let server = thread::spawn(move || {
        for _ in 0..9 {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = String::new();
            BufReader::new(stream.try_clone().unwrap())
                .read_line(&mut request)
                .unwrap();
            let request: Value = serde_json::from_str(&request).unwrap();
            let body = match request["method"].as_str() {
                Some("vm.exec") => {
                    let cmd0 = request["params"]["cmd"][0].as_str().unwrap_or("");
                    let stdout = if cmd0 == "ps" {
                        "1 root 0.0 0.1 /sbin/init\n"
                    } else if cmd0 == "systemctl" {
                        "ssh.service loaded active running OpenBSD Secure Shell server\n"
                    } else {
                        "hello\n"
                    };
                    json!({
                        "jsonrpc": "2.0",
                        "result": {
                            "exit": 0,
                            "stdout": stdout,
                            "stderr": "",
                            "truncated": false,
                        },
                        "id": request["id"],
                    })
                }
                Some("vm.list") => json!({
                    "jsonrpc": "2.0",
                    "result": [{
                        "vm_id": "web",
                        "state": "running",
                        "pid": 42,
                        "bundle": "/state/vms/web",
                    }],
                    "id": request["id"],
                }),
                Some("net.list") => json!({
                    "jsonrpc": "2.0",
                    "result": {
                        "networks": [],
                        "attachments": [{
                            "vm_id": "web",
                            "network": "lan",
                            "ip": "10.70.0.10",
                        }],
                    },
                    "id": request["id"],
                }),
                Some("vm.agent.health") => json!({
                    "jsonrpc": "2.0",
                    "result": {"status": "ok"},
                    "id": request["id"],
                }),
                Some("vm.agent.version") => json!({
                    "jsonrpc": "2.0",
                    "result": {
                        "v": 1,
                        "agent_version": "0.1.0",
                        "capabilities": ["exec"],
                    },
                    "id": request["id"],
                }),
                Some("vm.agent.report_ip") => json!({
                    "jsonrpc": "2.0",
                    "result": {"interfaces": []},
                    "id": request["id"],
                }),
                Some("vm.agent.systemd.status") => json!({
                    "jsonrpc": "2.0",
                    "result": {"available": false},
                    "id": request["id"],
                }),
                other => panic!("unexpected method {other:?}"),
            };
            writeln!(stream, "{body}").unwrap();
        }
    });

    let exec = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args([
            "vm", "exec", "web", "--format", "json", "--", "echo", "hello",
        ])
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    assert!(exec.status.success(), "{exec:?}");
    let exec_env: Value = serde_json::from_slice(&exec.stdout).unwrap();
    assert_eq!(exec_env["command"], "vm.exec");
    assert_eq!(exec_env["exec"]["stdout"], "hello\n");

    let inspect = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["vm", "inspect", "web", "--format", "json"])
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    assert!(inspect.status.success(), "{inspect:?}");
    let inspect_env: Value = serde_json::from_slice(&inspect.stdout).unwrap();
    assert_eq!(inspect_env["command"], "vm.inspect");
    assert_eq!(inspect_env["networks"][0]["ip"], "10.70.0.10");
    assert_eq!(inspect_env["agent"]["state"], "ready");

    let services = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["vm", "services", "web", "--format", "json"])
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    assert!(services.status.success(), "{services:?}");
    let services_env: Value = serde_json::from_slice(&services.stdout).unwrap();
    assert_eq!(services_env["command"], "vm.services");

    let guest_ps = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["vm", "ps", "web", "--format", "json"])
        .env("VZCTL_STATE_DIR", &state)
        .output()
        .unwrap();
    assert!(guest_ps.status.success(), "{guest_ps:?}");
    let ps_env: Value = serde_json::from_slice(&guest_ps.stdout).unwrap();
    assert_eq!(ps_env["command"], "vm.ps");
    assert_eq!(ps_env["summary"]["processes"], 1);

    server.join().unwrap();
    fs::remove_dir_all(&state).unwrap();
}

// Execute the actual guest argv in an isolated folder and model the v1
// agent's per-stream cap and JSON frame limit. No helper or VM is needed.
fn transfer_exec(listener: &UnixListener, guest: &Path) {
    use base64::Engine;
    use std::io::Seek;

    let (mut stream, _) = listener.accept().unwrap();
    let mut line = String::new();
    BufReader::new(&stream).read_line(&mut line).unwrap();
    let request: Value = serde_json::from_str(&line).unwrap();
    assert_eq!(request["method"], "vm.exec");
    let params = &request["params"];
    let cmd: Vec<String> = serde_json::from_value(params["cmd"].clone()).unwrap();
    let mut stdin = tempfile::tempfile().unwrap();
    if let Some(input) = params["stdin_b64"].as_str() {
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(input)
            .unwrap();
        assert!(bytes.len() <= 256 * 1024);
        stdin.write_all(&bytes).unwrap();
        stdin.rewind().unwrap();
    }
    let output = Command::new(&cmd[0])
        .args(&cmd[1..])
        .current_dir(guest)
        .stdin(stdin)
        .output()
        .unwrap();
    let mut result = json!({
        "exit": output.status.code(),
        "stdout": String::from_utf8_lossy(&output.stdout),
        "stderr": String::from_utf8_lossy(&output.stderr),
        "truncated": false,
    });
    if output.stdout.len() > 256 * 1024 || serde_json::to_vec(&result).unwrap().len() > 1_048_576 {
        result["stdout"] = json!("");
        result["truncated"] = json!(true);
    }
    let reply = json!({"jsonrpc": "2.0", "result": result, "id": request["id"]});
    writeln!(stream, "{reply}").unwrap();
}

fn transfer(state: &Path, src: &str, dst: &str, exit: i32) -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(["vm", "transfer", "web", src, dst, "--format", "json"])
        .env("VZCTL_STATE_DIR", state)
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(exit), "{output:?}");
    let payload: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(payload["command"], "vm.transfer");
    payload
}

#[test]
fn vm_transfer_push_and_pull() {
    let state = state_directory();
    write_bundle(&state, "web", &[]);
    let guest = state.join("guest");
    fs::create_dir(&guest).unwrap();
    let name = "-file '$(touch unwanted)' $HOME";
    let remote = format!("web:{name}");
    let src = state.join("source");
    let dst = state.join("destination");
    let listener = UnixListener::bind(state.join("vz.sock")).unwrap();
    let sizes = [
        0,
        11,
        128 * 1024,
        128 * 1024 + 1,
        192 * 1024,
        192 * 1024 + 1,
        256 * 1024,
    ];
    let guest_dir = guest.clone();
    let server = thread::spawn(move || {
        for size in sizes {
            transfer_exec(&listener, &guest_dir);
            transfer_exec(&listener, &guest_dir);
            if size > 128 * 1024 {
                transfer_exec(&listener, &guest_dir);
            }
        }
    });
    for size in sizes {
        let mut bytes = vec![0u8; size];
        for (i, byte) in bytes.iter_mut().step_by(8).enumerate() {
            *byte = i as u8;
        }
        fs::write(&src, &bytes).unwrap();
        let push = transfer(&state, src.to_str().unwrap(), &remote, 0);
        assert_eq!(push["transfer"]["direction"], "push");
        assert_eq!(push["transfer"]["bytes"], size);
        assert_eq!(fs::read(guest.join(name)).unwrap(), bytes);
        let pull = transfer(&state, &remote, dst.to_str().unwrap(), 0);
        assert_eq!(pull["transfer"]["direction"], "pull");
        assert_eq!(pull["transfer"]["bytes"], size);
        assert_eq!(fs::read(&dst).unwrap(), bytes);
    }
    assert!(!guest.join("unwanted").exists());
    server.join().unwrap();
    fs::remove_dir_all(&state).unwrap();
}

#[test]
fn vm_transfer_refuses_oversized_missing_and_changing_files() {
    let state = state_directory();
    let src = state.join("source");
    let dst = state.join("destination");
    fs::write(&src, vec![1; 256 * 1024 + 1]).unwrap();
    fs::write(&dst, "keep").unwrap();
    // Reject oversized pushes before contacting the guest.
    transfer(&state, src.to_str().unwrap(), "web:target", 12);
    let listener = UnixListener::bind(state.join("vz.sock")).unwrap();
    let guest = state.clone();
    let server = thread::spawn(move || {
        transfer_exec(&listener, &guest); // Missing.
        transfer_exec(&listener, &guest); // Oversized.
        transfer_exec(&listener, &guest);
        let mut bytes = vec![1; 256 * 1024];
        fs::write(guest.join("changing"), &bytes).unwrap();
        transfer_exec(&listener, &guest);
        // Same length and identical overlap. Only the digest identifies the new version.
        bytes[0] = 2;
        fs::write(guest.join("changing"), &bytes).unwrap();
        transfer_exec(&listener, &guest);
    });
    transfer(&state, "web:missing", dst.to_str().unwrap(), 18);
    transfer(&state, "web:source", dst.to_str().unwrap(), 12);
    transfer(&state, "web:changing", dst.to_str().unwrap(), 18);
    assert_eq!(fs::read(&dst).unwrap(), b"keep");
    server.join().unwrap();
    fs::remove_dir_all(&state).unwrap();
}
