use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::process::Command;

/// Runs without a supervisor, so test stacks never reach a real registry.
fn vzctl() -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_vzctl"));
    command.env("VZCTL_STATE_DIR", "/nonexistent/vzctl-stack-cli");
    command
}

#[test]
fn stack_init_announces_the_directory_to_the_supervisor() {
    let state = tempfile::tempdir_in("/private/tmp").unwrap();
    let listener = UnixListener::bind(state.path().join("vz.sock")).unwrap();
    let supervisor = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut line = String::new();
        BufReader::new(&stream).read_line(&mut line).unwrap();
        writeln!(
            stream,
            "{}",
            json!({"jsonrpc": "2.0", "result": {}, "id": 1})
        )
        .unwrap();
        serde_json::from_str::<Value>(&line).unwrap()
    });
    let stack = state.path().join("infra");
    let output = vzctl()
        .env("VZCTL_STATE_DIR", state.path())
        .args(["stack", "init", "--name", "lab"])
        .arg(&stack)
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let request = supervisor.join().unwrap();
    assert_eq!(request["method"], "stack.register");
    assert_eq!(request["params"], json!({"path": stack, "name": "lab"}));
}

#[test]
fn stack_init_writes_valid_config() {
    let root = std::env::temp_dir().join(format!("vzctl-stack-init-{}", std::process::id()));
    fs::create_dir_all(&root).unwrap();
    let stack_dir = root.join("lab");
    let output = vzctl()
        .args(["stack", "init", "--name", "lab", "--format", "json"])
        .arg(&stack_dir)
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(envelope["command"], "stack.init");
    assert_eq!(envelope["status"], "ok");

    let config_path = stack_dir.join("hypernetwork.config.yaml");
    assert!(config_path.is_file());

    let validate = vzctl()
        .args(["validate", "-C"])
        .arg(&config_path)
        .arg("--format")
        .arg("json")
        .output()
        .unwrap();
    assert!(validate.status.success(), "{validate:?}");
}

#[test]
fn stack_init_rejects_existing_config_without_force() {
    let root =
        std::env::temp_dir().join(format!("vzctl-stack-init-existing-{}", std::process::id()));
    fs::create_dir_all(&root).unwrap();
    let first = vzctl()
        .args(["stack", "init", "--name", "lab"])
        .arg(&root)
        .output()
        .unwrap();
    assert!(first.status.success(), "{first:?}");

    let second = vzctl()
        .args(["stack", "init", "--name", "lab"])
        .arg(&root)
        .output()
        .unwrap();
    assert_eq!(second.status.code(), Some(3));
}

#[test]
fn stack_vm_add_assigns_next_free_ip() {
    let root = std::env::temp_dir().join(format!("vzctl-stack-vm-{}", std::process::id()));
    fs::create_dir_all(&root).unwrap();
    vzctl()
        .args(["stack", "init", "--name", "lab"])
        .arg(&root)
        .status()
        .unwrap();

    let add = vzctl()
        .args([
            "stack",
            "vm",
            "add",
            "web",
            "-C",
            root.to_str().unwrap(),
            "--disk",
            "20G",
            "--format",
            "json",
        ])
        .output()
        .unwrap();
    assert!(add.status.success(), "{add:?}");
    let envelope: Value = serde_json::from_slice(&add.stdout).unwrap();
    assert_eq!(envelope["vm"], "web");
    assert_eq!(envelope["ip"], "10.80.0.10");
    let config = fs::read_to_string(root.join("hypernetwork.config.yaml")).unwrap();
    assert!(config.contains("disk: 20G"));
    assert!(!config.contains("dataDisk:"));

    let collision = vzctl()
        .args([
            "stack",
            "vm",
            "add",
            "db",
            "-C",
            root.to_str().unwrap(),
            "--ip",
            "10.80.0.10",
        ])
        .output()
        .unwrap();
    assert_eq!(collision.status.code(), Some(3));
}

#[test]
fn stack_vm_add_rejects_memory_below_supported_minimum() {
    let root = std::env::temp_dir().join(format!("vzctl-stack-vm-memory-{}", std::process::id()));
    fs::create_dir_all(&root).unwrap();
    vzctl()
        .args(["stack", "init", "--name", "lab"])
        .arg(&root)
        .status()
        .unwrap();

    let config_path = root.join("hypernetwork.config.yaml");
    let before = fs::read_to_string(&config_path).unwrap();
    let add = vzctl()
        .args([
            "stack",
            "vm",
            "add",
            "web",
            "-C",
            root.to_str().unwrap(),
            "--memory",
            "6",
            "--format",
            "json",
        ])
        .output()
        .unwrap();

    assert_eq!(add.status.code(), Some(3));
    let envelope: Value = serde_json::from_slice(&add.stdout).unwrap();
    assert_eq!(envelope["command"], "stack.vm.add");
    assert!(envelope["errors"][0]["message"]
        .as_str()
        .unwrap()
        .contains("at least 256 MiB"));
    assert!(envelope["errors"][0]["message"]
        .as_str()
        .unwrap()
        .contains("6Gi"));
    assert_eq!(fs::read_to_string(config_path).unwrap(), before);
}

#[test]
fn stack_graphics_roundtrips_through_the_vm_editor() {
    use std::io::Write;
    use std::process::Stdio;

    let root = tempfile::tempdir().unwrap();
    let cli = |args: &[&str]| {
        let mut command = vzctl();
        command
            .args(["stack", "vm"])
            .args(args)
            .arg("-C")
            .arg(root.path())
            .args(["--format", "json"]);
        command
    };
    assert!(vzctl()
        .args(["stack", "init", "--name", "lab"])
        .arg(root.path())
        .status()
        .unwrap()
        .success());
    let add = cli(&["add", "desk", "--graphics"]).output().unwrap();
    assert!(add.status.success(), "{add:?}");
    let config = cli(&["config"]).output().unwrap();
    let result: Value = serde_json::from_slice(&config.stdout).unwrap();
    let vm = &result["vms"]["desk"];
    assert_eq!(vm["graphics"], true);
    let mut edit = cli(&["edit", "lab/desk"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    writeln!(edit.stdin.take().unwrap(), "{}", serde_json::json!({
        "action": "resources", "revision": vm["revision"], "cpus": 2, "memory": "4Gi", "graphics": false
    })).unwrap();
    let reply = edit.wait_with_output().unwrap();
    assert!(reply.status.success(), "{reply:?}");
    let updated: Value = serde_json::from_slice(&reply.stdout).unwrap();
    assert_eq!(updated["vms"]["desk"]["graphics"], false);
    let yaml = fs::read_to_string(root.path().join("hypernetwork.config.yaml")).unwrap();
    assert!(!yaml.contains("graphics: true"));
}

#[test]
fn stack_vm_add_accepts_explicit_gib_memory() {
    let root =
        std::env::temp_dir().join(format!("vzctl-stack-vm-memory-gib-{}", std::process::id()));
    fs::create_dir_all(&root).unwrap();
    vzctl()
        .args(["stack", "init", "--name", "lab"])
        .arg(&root)
        .status()
        .unwrap();

    let add = vzctl()
        .args([
            "stack",
            "vm",
            "add",
            "web",
            "-C",
            root.to_str().unwrap(),
            "--memory",
            "6Gi",
        ])
        .output()
        .unwrap();

    assert!(add.status.success(), "{add:?}");
    let config = fs::read_to_string(root.join("hypernetwork.config.yaml")).unwrap();
    assert!(config.contains("memory: 6Gi"));
}

#[test]
fn stack_net_remove_fails_when_vm_attached() {
    let root = std::env::temp_dir().join(format!("vzctl-stack-net-{}", std::process::id()));
    fs::create_dir_all(&root).unwrap();
    vzctl()
        .args(["stack", "init", "--name", "lab"])
        .arg(&root)
        .status()
        .unwrap();
    vzctl()
        .args(["stack", "vm", "add", "web", "-C", root.to_str().unwrap()])
        .status()
        .unwrap();

    let remove = vzctl()
        .args([
            "stack",
            "net",
            "remove",
            "lan",
            "-C",
            root.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert_eq!(remove.status.code(), Some(3));
}

#[test]
fn stack_volume_and_mount_round_trip() {
    let root = std::env::temp_dir().join(format!("vzctl-stack-mount-{}", std::process::id()));
    fs::create_dir_all(&root).unwrap();
    vzctl()
        .args(["stack", "init", "--name", "lab"])
        .arg(&root)
        .status()
        .unwrap();
    vzctl()
        .args(["stack", "vm", "add", "web", "-C", root.to_str().unwrap()])
        .status()
        .unwrap();
    fs::create_dir_all(root.join("share")).unwrap();
    vzctl()
        .args([
            "stack",
            "volume",
            "add",
            "app",
            "./share",
            "-C",
            root.to_str().unwrap(),
        ])
        .status()
        .unwrap();
    vzctl()
        .args([
            "stack",
            "mount",
            "add",
            "web",
            "--source",
            "app",
            "--target",
            "/srv/app",
            "-C",
            root.to_str().unwrap(),
        ])
        .status()
        .unwrap();

    let config_path = root.join("hypernetwork.config.yaml");
    let before = fs::read_to_string(&config_path).unwrap();
    assert!(before.contains("source: app"));
    assert!(before.contains("target: /srv/app"));

    vzctl()
        .args([
            "stack",
            "mount",
            "remove",
            "web",
            "--target",
            "/srv/app",
            "-C",
            root.to_str().unwrap(),
        ])
        .status()
        .unwrap();

    let after = fs::read_to_string(&config_path).unwrap();
    assert!(!after.contains("target: /srv/app"));
}

#[test]
fn scoped_vm_edits_preserve_yaml_and_reject_stale_or_foreign_targets() {
    use serde_json::json;
    use std::io::Write;
    use std::process::Stdio;

    let root = std::env::temp_dir().join(format!("vzctl-stack-edit-{}", std::process::id()));
    fs::create_dir(&root).unwrap();
    assert!(vzctl()
        .args(["stack", "init", "--name", "lab"])
        .arg(&root)
        .status()
        .unwrap()
        .success());
    let file = root.join("hypernetwork.config.yaml");
    fs::write(
        &file,
        format!(
            "# retain this header\n{}",
            fs::read_to_string(&file).unwrap()
        ),
    )
    .unwrap();
    let edit = |id: &str, body: Value| {
        let mut cli = vzctl()
            .args(["stack", "vm", "edit", id, "--format", "json", "-C"])
            .arg(&root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        cli.stdin
            .take()
            .unwrap()
            .write_all(body.to_string().as_bytes())
            .unwrap();
        let reply = cli.wait_with_output().unwrap();
        serde_json::from_slice::<Value>(&reply.stdout).unwrap()
    };
    let created = edit(
        "lab/host",
        json!({"action":"create","from":"ubuntu-base","disk":"8G","cpus":2,
        "memory":"1GiB","network":"lan","roles":[]}),
    );
    let revision = created["vms"]["host"]["revision"].as_str().unwrap();
    let new = json!({"action":"replace","revision":revision,"from":"ubuntu-base","disk":"16G","cpus":3,"memory":"2GiB"});
    let before = fs::read_to_string(&file).unwrap();
    assert_eq!(edit("other/host", new.clone())["status"], "fail");
    assert_eq!(fs::read_to_string(&file).unwrap(), before);
    assert_eq!(edit("lab/host", new)["vms"]["host"]["disk"], "16G");
    let changed = fs::read_to_string(&file).unwrap();
    assert!(changed.starts_with("# retain this header"));
    assert!(changed.contains("10.80.0.10"));
    assert_eq!(
        edit("lab/host", json!({"action":"delete","revision":revision}))["status"],
        "fail"
    );
    assert_eq!(fs::read_to_string(&file).unwrap(), changed);
    fs::remove_dir_all(&root).unwrap();
}
