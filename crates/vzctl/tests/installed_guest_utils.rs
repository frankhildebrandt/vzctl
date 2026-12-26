use base64::Engine;
use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::process::Command;
use std::thread;

const CONFIG: &str = "apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: demo }
spec:
  project: demo
  domain: demo.vz.test
  dns:
    enabled: false
    hostResolver: false
    hostListen: 127.0.0.1:15353
    forward: { enabled: false, upstream: system }
  routes: []
  policies: []
  images:
    base: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    lan: { cidr: 10.80.0.0/24, mode: shared }
  vms:
    web: { from: base, clone: linked, disk: 4G, networks: [{ name: lan, ip: 10.80.0.10 }] }
";

/// Run the actual resumed apply against a fake supervisor/guest. The packaging
/// smoke can select the installed CLI after removing the temporary build tree.
#[test]
fn resumed_apply_deploys_embedded_agent_without_go() {
    let dir = tempfile::tempdir_in("/tmp").unwrap();
    let state = dir.path();
    fs::write(state.join("hypernetwork.config.yaml"), CONFIG).unwrap();
    fs::write(state.join("iwatch"), b"fixture iwatch").unwrap();
    let listener = UnixListener::bind(state.join("vz.sock")).unwrap();
    let server = thread::spawn(move || {
        let mut uploaded = Vec::new();
        let mut restarted = false;
        let mut health_polls = 0;
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            let mut line = String::new();
            BufReader::new(&stream).read_line(&mut line).unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            let params = &request["params"];
            let method = request["method"].as_str().unwrap();
            let result = match method {
                "stack.inspect" => {
                    json!({"resources": [], "journal": {"id": "fixture", "payload": r#"{"mode":"apply"}"#}})
                }
                "stack.journal.resume" => {
                    assert_eq!(params["expected_journal_id"], "fixture");
                    json!({"id":"fixture","step":"ensure_guest_utils"})
                }
                "net.list" => json!({"networks":[],"attachments":[]}),
                "vm.exec" => {
                    let script = params["cmd"]
                        .as_array()
                        .unwrap()
                        .last()
                        .unwrap()
                        .as_str()
                        .unwrap();
                    if script == "cat >> /tmp/vzctl-agent.staging" {
                        uploaded.extend(
                            base64::engine::general_purpose::STANDARD
                                .decode(params["stdin_b64"].as_str().unwrap())
                                .unwrap(),
                        );
                    }
                    restarted |= script.contains("systemctl restart vzctl-agent.service");
                    json!({"exit":0})
                }
                "vm.agent.health" => {
                    health_polls += 1;
                    // The queued restart initially leaves the old process reachable.
                    json!({"uptime_ms": if health_polls == 1 { 600_000 } else { 0 }})
                }
                "vm.agent.version" => {
                    assert!(restarted && health_polls >= 2);
                    json!({"agent_version":env!("VZCTL_BUILT_AGENT_VERSION")})
                }
                other if other.starts_with("vm.") => panic!("unexpected VM RPC {other}"),
                _ => json!({}),
            };
            writeln!(stream, "{}", json!({"id":request["id"], "result":result})).unwrap();
            if method == "stack.finish" {
                break;
            }
        }
        uploaded
    });

    let cli = std::env::var_os("VZCTL_TEST_INSTALLED_CLI")
        .unwrap_or_else(|| env!("CARGO_BIN_EXE_vzctl").into());
    let output = Command::new(cli)
        .args(["apply", "--resume", "--format", "json", "-C"])
        .arg(state)
        .env("VZCTL_STATE_DIR", state)
        .env("VZCTL_IWATCH_VERSION", "v0.1.0")
        .env("VZCTL_IWATCH_BIN", state.join("iwatch"))
        .env_remove("VZCTL_AGENT_VERSION")
        .env("PATH", state)
        .current_dir(state)
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let result: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["journal"]["status"], "done");

    let agent = server.join().unwrap();
    assert_eq!(agent.get(..4), Some(b"\x7fELF".as_slice()));
    assert_eq!(agent.get(18..20), Some(183_u16.to_le_bytes().as_slice())); // EM_AARCH64
    let bundle = fs::read_dir(state.join("guest-utils"))
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    assert_eq!(agent, fs::read(bundle.join("vzctl-agent")).unwrap());
    for name in [
        "vzctl-agent.service",
        "vzctl-agent.path",
        "vzctl-agent-tmpfiles.conf",
        "vzctl-agent.openrc",
        "install-agent",
        "image-metadata.json",
    ] {
        assert!(fs::metadata(bundle.join(name)).unwrap().len() > 0, "{name}");
    }
}
