//! `networks.*.mode: host` never had an effect: refused for new work, while
//! stacks that already contain it stay removable.
use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::path::Path;
use std::process::{Command, Output};

const CONFIG: &str = r#"apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: lab }
spec:
  project: lab
  domain: lab.vz.test
  dns: { enabled: false, hostResolver: false, hostListen: "127.0.0.1:15353", forward: { enabled: false, upstream: system } }
  images: { base: { from: ubuntu, role: base, tag: v1 } }
  networks:
    lan: { cidr: 10.90.0.0/24, mode: host }
    spare: { cidr: 10.91.0.0/24, mode: host }
  routes: []
  policies: []
  vms:
    web: { from: base, disk: 8G, networks: [{ name: lan, ip: 10.90.0.10 }] }
"#;

/// Stack with `mode: host` and a supervisor that knows nothing yet.
fn stack() -> tempfile::TempDir {
    let root = tempfile::tempdir_in("/private/tmp").unwrap();
    fs::write(root.path().join("hypernetwork.config.yaml"), CONFIG).unwrap();
    let listener = UnixListener::bind(root.path().join("vz.sock")).unwrap();
    std::thread::spawn(move || {
        for connection in listener.incoming() {
            let mut stream = connection.unwrap();
            let mut line = String::new();
            BufReader::new(&stream).read_line(&mut line).unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            let result = match request["method"].as_str().unwrap() {
                "stack.inspect" => json!({"resources": [], "journal": null, "lease": null}),
                "stack.begin" => json!({"id": "journal"}),
                "net.list" => json!({"networks": [], "attachments": []}),
                "vm.list" => json!([]),
                _ => json!({}),
            };
            let _ = writeln!(stream, "{}", json!({"id": 1, "result": result}));
        }
    });
    root
}

fn vzctl(root: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .args(args)
        .args(["--format", "json", "-C"])
        .arg(root)
        .env("VZCTL_STATE_DIR", root)
        .output()
        .unwrap()
}

#[test]
fn new_work_with_host_mode_is_refused() {
    let stack = stack();
    for args in [
        &["validate"][..],
        &["plan"],
        &["diff"],
        &["up"],
        &["apply", "--force"],
        &[
            "stack",
            "net",
            "add",
            "x",
            "--cidr",
            "10.92.0.0/24",
            "--mode",
            "host",
        ],
    ] {
        let output = vzctl(stack.path(), args);
        assert_eq!(output.status.code(), Some(3), "{args:?}: {output:?}");
        let text = String::from_utf8(output.stdout).unwrap();
        assert!(text.contains("mode host is not supported"), "{text}");
        assert!(text.contains("natEgress: false"), "{text}");
    }
}

#[test]
fn existing_stacks_with_host_mode_can_be_inspected_and_removed() {
    let stack = stack();
    let status = vzctl(stack.path(), &["stack", "status"]);
    let text = String::from_utf8(status.stdout).unwrap();
    assert_ne!(status.status.code(), Some(3), "{text}");
    assert!(!text.contains("not supported"), "{text}");
    for args in [&["stack", "net", "remove", "spare"][..], &["down"]] {
        let output = vzctl(stack.path(), args);
        assert!(output.status.success(), "{args:?}: {output:?}");
    }
}

#[test]
fn down_accepts_legacy_disk_and_network_settings() {
    let stack = stack();
    let legacy = CONFIG
        .replace("mode: host", "mode: shared")
        .replace("10.91.0.0/24", "10.0.0.0/7")
        .replace("disk: 8G", "dataDisk: 512M")
        .replace("10.90.0.10", "10.90.0.4");
    fs::write(stack.path().join("hypernetwork.config.yaml"), legacy).unwrap();
    let output = vzctl(stack.path(), &["down"]);
    assert!(output.status.success(), "{output:?}");
}
