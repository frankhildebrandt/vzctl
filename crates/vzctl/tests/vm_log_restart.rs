use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::process::Command;
use std::thread;

const REGISTRY_MISS: &str = "guest agent not_found: service not found";

/// The empty connection after CLI exit stops the fake even when the CLI fails early.
fn restart(wait: &str, uptime: u64, first_http: Value) -> (i32, usize, usize) {
    let state = tempfile::tempdir_in("/tmp").unwrap();
    let socket = state.path().join("vz.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let server = thread::spawn(move || {
        let mut posts = 0;
        let mut health_checks = 0;
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            let mut line = String::new();
            if BufReader::new(&stream).read_line(&mut line).unwrap() == 0 {
                break;
            }
            let request: Value = serde_json::from_str(&line).unwrap();
            let mut response = match request["method"].as_str().unwrap() {
                "vm.agent.services.list" => json!({"result": {"services": []}}),
                "vm.agent.health" => {
                    health_checks += 1;
                    json!({"result": {"status": "ok", "uptime_ms": uptime}})
                }
                "vm.agent.services.http" => {
                    assert_eq!(request["params"]["method"], "POST");
                    assert_eq!(request["params"]["path"], "/api/restart");
                    posts += 1;
                    if posts == 1 {
                        first_http.clone()
                    } else {
                        json!({"result": {"status": 200}})
                    }
                }
                method => panic!("unexpected RPC {method}"),
            };
            response["jsonrpc"] = json!("2.0");
            response["id"] = request["id"].clone();
            writeln!(stream, "{response}").unwrap();
        }
        (posts, health_checks)
    });
    let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .env("VZCTL_STATE_DIR", state.path())
        .args([
            "vm",
            "logs",
            "web",
            "--source",
            "app",
            "--restart",
            "--wait-service",
            wait,
        ])
        .output()
        .unwrap();
    drop(UnixStream::connect(socket).unwrap());
    let (posts, health_checks) = server.join().unwrap();
    (output.status.code().unwrap(), posts, health_checks)
}

#[test]
fn waits_for_registration_only_after_a_recent_agent_start() {
    let missing = json!({"error": {"code": -32019, "message": REGISTRY_MISS}});
    assert_eq!(restart("1", 1_000, missing.clone()), (0, 2, 1));
    assert_eq!(restart("90", 120_001, missing.clone()), (18, 1, 1));
    assert_eq!(restart("0", 1_000, missing), (18, 1, 0));
}

#[test]
fn never_replays_a_post_that_reached_the_service() {
    let http_error = json!({"result": {"status": 404}});
    assert_eq!(restart("90", 1_000, http_error), (18, 1, 0));
}
