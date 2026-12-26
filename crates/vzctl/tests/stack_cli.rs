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

fn run_json(root: &std::path::Path, args: &[&str]) -> std::process::Output {
    vzctl()
        .args(args)
        .args(["--format", "json", "-C"])
        .arg(root)
        .output()
        .unwrap()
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
fn stack_init_without_registration_never_contacts_the_supervisor() {
    let state = tempfile::tempdir_in("/private/tmp").unwrap();
    let listener = UnixListener::bind(state.path().join("vz.sock")).unwrap();
    listener.set_nonblocking(true).unwrap();
    let stack = state.path().join("infra");
    let output = vzctl()
        .env("VZCTL_STATE_DIR", state.path())
        .args(["stack", "init", "--no-register", "--name", "My Lab", "-C"])
        .arg(&stack)
        .args(["--format", "json"])
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    assert_eq!(
        listener.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(envelope["project"], "my-lab");
    let validated = run_json(&stack, &["validate"]);
    assert!(validated.status.success(), "{validated:?}");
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
fn concurrent_stack_init_publishes_only_one_project_without_force() {
    use std::process::Stdio;

    let root = tempfile::tempdir().unwrap();
    let config = root.path().join("hypernetwork.config.yaml");
    let writers = ["blue", "green", "red"].map(|project| {
        vzctl()
            .args(["stack", "init", "--name", project, "--format", "json"])
            .arg(root.path())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap()
    });
    let mut winners = Vec::new();
    for writer in writers {
        let output = writer.wait_with_output().unwrap();
        let result: Value = serde_json::from_slice(&output.stdout).unwrap();
        if output.status.success() {
            winners.push(result["project"].clone());
        } else {
            assert_eq!(output.status.code(), Some(3), "{output:?}");
            assert!(result["error"]["message"]
                .as_str()
                .unwrap()
                .contains("--force"));
        }
    }
    let document: Value = serde_yaml::from_slice(&fs::read(&config).unwrap()).unwrap();
    assert_eq!(winners, [document["spec"]["project"].clone()]);
    let forced = vzctl()
        .args(["stack", "init", "--name", "replacement", "--force"])
        .arg(root.path())
        .output()
        .unwrap();
    assert!(forced.status.success(), "{forced:?}");
    let document: Value = serde_yaml::from_slice(&fs::read(config).unwrap()).unwrap();
    assert_eq!(document["spec"]["project"], "replacement");
    assert_eq!(fs::read_dir(root.path()).unwrap().count(), 2); // config and lock
}

#[test]
fn stack_init_does_not_replace_a_dangling_symlink() {
    let root = tempfile::tempdir().unwrap();
    let config = root.path().join("hypernetwork.config.yaml");
    std::os::unix::fs::symlink("missing.yaml", &config).unwrap();
    let output = vzctl()
        .args(["stack", "init", "--name", "lab"])
        .arg(root.path())
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(3), "{output:?}");
    assert_eq!(
        fs::read_link(config).unwrap(),
        std::path::Path::new("missing.yaml")
    );
}

#[test]
fn stack_mutations_reject_unsupported_sizes_and_addresses_before_writing() {
    let root = tempfile::tempdir().unwrap();
    let run = |args: &[&str]| run_json(root.path(), args);
    let initial = run(&["stack", "init", "--name", "lab", "--cidr", "10.80.0.128/25"]);
    assert!(initial.status.success(), "{initial:?}");
    let config = root.path().join("hypernetwork.config.yaml");
    let before = fs::read(&config).unwrap();
    let reject = |args: &[&str], path: &str| {
        let output = run(args);
        assert_eq!(output.status.code(), Some(3), "{args:?} {output:?}");
        let result: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(result["errors"][0]["path"], path, "{result}");
        assert_eq!(before, fs::read(&config).unwrap());
    };
    reject(
        &[
            "stack",
            "init",
            "--force",
            "--name",
            "lab",
            "--cidr",
            "10.0.0.0/7",
        ],
        "$.spec.networks.lan.cidr",
    );
    for (flag, value, field) in [
        ("--disk", "512M", "disk"),
        ("--disk", "18446744073709551615T", "disk"),
        ("--ip", "10.80.0.131", "networks[0].ip"),
        ("--ip", "10.80.0.137", "networks[0].ip"),
    ] {
        reject(
            &["stack", "vm", "add", "web", flag, value],
            &format!("$.spec.vms.web.{field}"),
        );
    }
    let router = run(&[
        "stack",
        "vm",
        "add",
        "router",
        "--ip",
        "10.80.0.130",
        "--role",
        "router",
    ]);
    assert!(router.status.success(), "{router:?}");
    let guest = run(&["stack", "vm", "add", "web", "--disk", "4Gi"]);
    assert!(guest.status.success(), "{guest:?}");
    let result: Value = serde_json::from_slice(&guest.stdout).unwrap();
    assert_eq!(result["ip"], "10.80.0.138");
}

#[test]
fn docker_bridge_is_declared_but_unavailable_for_single_nic_creation() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../examples/edge-dmz");
    let output = run_json(&root, &["stack", "vm", "config"]);
    assert!(output.status.success(), "{output:?}");
    let result: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["networks"], json!(["dmz", "lan"]));
    assert_eq!(
        result["declaredNetworks"],
        json!(["containers", "dmz", "lan"])
    );
}

#[test]
fn unsupported_legacy_settings_are_reported_offline_and_can_be_repaired() {
    let root = tempfile::tempdir().unwrap();
    let config = root.path().join("hypernetwork.config.yaml");
    let legacy = include_str!("fixtures/validate/valid-full.yaml")
        .replace("disk: 40G", "dataDisk: 512M")
        .replace("10.80.0.50", "10.80.0.4");
    fs::write(&config, &legacy).unwrap();
    let run = |args: &[&str]| run_json(root.path(), args);
    for args in [
        &["validate"][..],
        &["plan"],
        &["diff"],
        &["up"],
        &["apply", "--force"],
    ] {
        let output = run(args);
        assert_eq!(output.status.code(), Some(3), "{args:?} {output:?}");
        let result = String::from_utf8(output.stdout).unwrap();
        assert!(result.contains("$.spec.vms.web.disk"), "{result}");
        assert!(
            result.contains("$.spec.vms.docker.networks[0].ip"),
            "{result}"
        );
        assert_eq!(legacy, fs::read_to_string(&config).unwrap());
    }
    assert!(run(&["stack", "vm", "config"]).status.success());
    assert!(run(&["stack", "vm", "remove", "web"]).status.success());
    assert!(run(&["stack", "vm", "remove", "docker"]).status.success());
    assert!(run(&["validate"]).status.success());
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
