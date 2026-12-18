//! Race the real Docker CLI against maintenance using an isolated supervisor.
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::process::{Command, Output, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

/// Hold a single RPC so another CLI process can run at a precise point.
fn supervisor(
    listener: UnixListener,
    mut running: bool,
    pause: &str,
    paused: mpsc::Sender<(UnixStream, Value)>,
) -> usize {
    let mut stops = 0;
    for stream in listener.incoming() {
        let mut stream = stream.unwrap();
        let mut request = String::new();
        if BufReader::new(&stream).read_line(&mut request).unwrap() == 0 {
            break;
        }
        let request: Value = serde_json::from_str(&request).unwrap();
        let method = request["method"].as_str().unwrap();
        let result = match method {
            "vm.list" if running => json!([{"vm_id":"default/docker", "state":"running"}]),
            "vm.list" => json!([]),
            "vm.start" => {
                running = true;
                json!({"state":"starting"})
            }
            "vm.agent.health" => json!({"status":"starting"}),
            "vm.agent.stats" => json!({"cpu":{"percent":0}, "load1":0}),
            "vm.exec" => json!({"exit":0, "stdout":""}),
            "vm.stop" => {
                stops += 1;
                running = false;
                json!({})
            }
            method => panic!("unexpected RPC {method}"),
        };
        let reply = json!({"jsonrpc":"2.0", "id":request["id"], "result":result});
        if method == pause && (method != "vm.exec" || request["params"]["cmd"][2] == "fstrim") {
            paused.send((stream, reply)).unwrap();
        } else {
            writeln!(stream, "{reply}").unwrap();
        }
    }
    stops
}

fn docker(state: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_vzctl"));
    command
        .env("VZCTL_STATE_DIR", state)
        .env("HOME", state)
        .arg("docker");
    command
}

fn summary(output: Output) -> Value {
    assert!(output.status.success(), "{output:?}");
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    envelope["summary"].clone()
}

fn fixture() -> (tempfile::TempDir, UnixListener) {
    let state = tempfile::tempdir_in("/tmp").unwrap();
    let bundle = state.path().join("vms/default/docker");
    std::fs::create_dir_all(&bundle).unwrap();
    std::fs::write(bundle.join("vm.json"), "{}").unwrap();
    let listener = UnixListener::bind(state.path().join("vz.sock")).unwrap();
    (state, listener)
}

#[test]
fn idle_stop_waits_for_docker_start_and_recovers_after_interruption() {
    check_start(&["default", "ensure"]);
    check_start(&["--project", "default", "--", "buildx", "build", "."]);
}

fn check_start(args: &[&str]) {
    let (state, listener) = fixture();
    let (tx, rx) = mpsc::channel();
    let server = thread::spawn(move || supervisor(listener, false, "vm.agent.health", tx));
    let maintain = || {
        docker(state.path())
            .args(["default", "maintain", "--format", "json"])
            .output()
            .unwrap()
    };
    let mut start = docker(state.path())
        .args(args)
        .current_dir(state.path())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let waiting = rx.recv_timeout(Duration::from_secs(5));
    let during = waiting.as_ref().map(|_| maintain());
    start.kill().unwrap();
    start.wait().unwrap();
    let after = maintain();
    drop(UnixStream::connect(state.path().join("vz.sock")).unwrap());
    let stops = server.join().unwrap();
    let during = summary(during.unwrap());
    assert_eq!(during["actions"], json!([]));
    assert_eq!(during["keptBecause"], "Docker in use");
    assert!(summary(after)["actions"]
        .as_array()
        .unwrap()
        .contains(&json!("stop")));
    assert_eq!(stops, 1);
}

#[test]
fn an_idle_decision_expires_when_docker_is_used_during_prune_and_trim() {
    let (state, listener) = fixture();
    let (tx, rx) = mpsc::channel();
    let server = thread::spawn(move || supervisor(listener, true, "vm.exec", tx));
    let maintenance = docker(state.path())
        .args(["default", "maintain", "--format", "json"])
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let (mut stream, reply) = rx.recv_timeout(Duration::from_secs(5)).unwrap();
    let used = docker(state.path())
        .args(["default", "ensure"])
        .output()
        .unwrap();
    writeln!(stream, "{reply}").unwrap();
    let output = maintenance.wait_with_output().unwrap();
    drop(UnixStream::connect(state.path().join("vz.sock")).unwrap());
    let stops = server.join().unwrap();
    assert!(used.status.success(), "{used:?}");
    let report = summary(output);
    assert_eq!(report["actions"], json!(["prune", "trim"]));
    assert_eq!(report["keptBecause"], "used recently");
    assert_eq!(stops, 0);
}
