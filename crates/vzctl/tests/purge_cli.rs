//! Run the real CLI against a private supervisor socket, never a VM or host service.
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::{symlink, MetadataExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::thread;

const CONFIG: &str = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: front }
spec:
  project: shop
  domain: shop.vz.test
  hosts: [macbook, studio]
  dns: { enabled: true, hostResolver: false, hostListen: "127.0.0.1:15353", forward: { enabled: true, upstream: system } }
  images: { base: { from: ubuntu-latest, role: base } }
  networks: { lan: { cidr: 10.90.0.0/24, mode: shared, span: cluster } }
  volumes: { share: ./share }
  routes: []
  policies: []
  vms:
    web: { host: macbook, from: base, disk: 4G, dependsOn: [db], networks: [{ name: lan, ip: 10.90.0.10 }] }
    db: { host: macbook, from: base, disk: 8G, networks: [{ name: lan, ip: 10.90.0.20 }] }
"#;

struct Lab {
    root: tempfile::TempDir,
    state: PathBuf,
    config: PathBuf,
    resources: Vec<Value>,
    helpers: Vec<Value>,
    nets: Value,
    journal: Value,
}

fn entry(id: &str) -> Value {
    json!({"kind":"vm","name":id,"state":"running","labels":{
        "managed-by":"vzctl", "project":"shop", "stack_id":"shop:front", "spec":"{}"
    }})
}

fn tree(dir: &Path) -> BTreeMap<PathBuf, (u64, std::time::SystemTime, Vec<u8>)> {
    let mut result = BTreeMap::new();
    for entry in fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        let meta = fs::symlink_metadata(&path).unwrap();
        let data = if meta.is_symlink() {
            fs::read_link(&path)
                .unwrap()
                .as_os_str()
                .as_encoded_bytes()
                .to_vec()
        } else if meta.is_file() {
            fs::read(&path).unwrap()
        } else if meta.is_dir() {
            result.extend(tree(&path));
            Vec::new()
        } else {
            continue;
        };
        result.insert(path, (meta.ino(), meta.modified().unwrap(), data));
    }
    result
}

struct Run {
    output: Value,
    calls: Vec<Value>,
}

impl Run {
    fn methods(&self) -> Vec<&str> {
        self.calls
            .iter()
            .map(|r| r["method"].as_str().unwrap())
            .collect()
    }
    fn action(&self, kind: &str, name: &str) -> &Value {
        self.output["actions"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["kind"] == kind && row["name"] == name)
            .unwrap_or_else(|| panic!("missing {kind} {name} in {}", self.output))
    }
    fn id(&self) -> &str {
        self.output["plan_id"].as_str().unwrap()
    }
    fn read_only(&self) {
        assert_eq!(
            self.methods(),
            ["stack.inspect", "vm.list", "net.list", "port.list"]
        );
    }
}

impl Lab {
    fn new() -> Self {
        let root = tempfile::tempdir_in("/private/tmp").unwrap();
        let state = root.path().join("s");
        let project = root.path().join("stack");
        let config = project.join("hypernetwork.config.yaml");
        fs::create_dir_all(project.join("share")).unwrap();
        fs::write(project.join("share/host.txt"), "keep").unwrap();
        fs::write(&config, CONFIG).unwrap();
        fs::create_dir_all(state.join("images")).unwrap();
        fs::write(state.join("cluster.json"), r#"{"name":"macbook"}"#).unwrap();
        let base = state.join("images/base.raw");
        fs::write(&base, "base").unwrap();
        let mut helpers = Vec::new();
        let mut resources = Vec::new();
        for id in ["shop/db", "shop/web"] {
            let path = state.join("vms").join(id);
            fs::create_dir_all(&path).unwrap();
            fs::write(path.join("disk.raw"), id).unwrap();
            fs::write(path.join("vm.json"), json!({
                "vm_id": id, "managed-by": "vzctl", "identity":{"instance_id":format!("instance-{}", id.split_once('/').unwrap().1)},
                "disks":{"root":{"path":path.join("disk.raw")}}, "base":{"path":base,"name":"base","read_only":true},
                "cloud_init":{"agent_token":"never-print-this"}
            }).to_string()).unwrap();
            resources.push(entry(id));
            helpers.push(
                json!({"vm_id":id,"bundle":path,"state":"running","pid":77,"helper_start_us":1234}),
            );
        }
        let nets = json!({
            "ports":[{"vm_id":"shop/db","bind":"127.0.0.1","host_port":5432,"project":"shop","stack":"shop:front"}],
            "networks":[
                {"id":"lan","name":"lan","project":"other","stack":"other:x","labels":{"managed-by":"vzctl"}},
                {"id":"shop/lan","name":"lan","project":"shop","stack":"shop:front","cidr":"10.90.0.0/24","labels":{"managed-by":"vzctl"}}
            ],
            "attachments":[{"vm_id":"shop/db","network":"lan","network_id":"shop/lan","project":"shop","stack":"shop:front"}]
        });
        Self {
            root,
            state,
            config,
            resources,
            helpers,
            nets,
            journal: Value::Null,
        }
    }

    fn bundle(&self, key: &str) -> PathBuf {
        self.state.join("vms/shop").join(key)
    }

    fn change_vm(&self, key: &str, change: impl FnOnce(&mut Value)) {
        let path = self.bundle(key).join("vm.json");
        let mut manifest: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        change(&mut manifest);
        fs::write(path, manifest.to_string()).unwrap();
    }

    fn volume(&self, connected: bool) -> PathBuf {
        let home = self.root.path().join("mount/vzctl/AB-CD");
        let volumes = self.state.join("volumes");
        fs::create_dir_all(&volumes).unwrap();
        symlink(&home, volumes.join("AB-CD")).unwrap();
        let file = "disks/shop/web-disk-0123abcf.raw";
        if connected {
            fs::create_dir_all(home.join("disks/shop")).unwrap();
            fs::write(home.join(file), "external").unwrap();
        }
        let disk = self.bundle("web").join("disk.raw");
        fs::remove_file(&disk).unwrap();
        symlink(volumes.join("AB-CD").join(file), disk).unwrap();
        home.join(file)
    }

    fn run(&self, args: &[&str], code: i32) -> Run {
        self.execute(args, code, |_, _| {})
    }

    fn execute(
        &self,
        args: &[&str],
        code: i32,
        mut hook: impl FnMut(&Value, &mut Value) + Send + 'static,
    ) -> Run {
        let socket = self.state.join("vz.sock");
        let server = UnixListener::bind(&socket).unwrap();
        let preview = args.contains(&"--dry-run");
        let before = tree(self.root.path());
        let resources = self.resources.clone();
        let mut helpers = self.helpers.clone();
        let mut nets = self.nets.clone();
        let mut journal = self.journal.clone();
        let worker = thread::spawn(move || {
            let mut calls = Vec::new();
            for stream in server.incoming() {
                let mut stream = stream.unwrap();
                let mut text = String::new();
                if BufReader::new(&stream).read_line(&mut text).unwrap() == 0 {
                    break;
                }
                let req: Value = serde_json::from_str(&text).unwrap();
                let params = &req["params"];
                let mut result = match req["method"].as_str().unwrap() {
                    "stack.inspect" => {
                        assert_eq!(params["stack_id"], "shop:front");
                        json!({"resources":resources, "journal":journal, "lease":null})
                    }
                    "vm.list" => json!(helpers),
                    "net.list" => nets.clone(),
                    "port.list" => json!({"ports":nets["ports"]}),
                    "stack.begin" => {
                        journal = json!({"id":"p1","payload":params.to_string(),"step":"validate"});
                        journal.clone()
                    }
                    "stack.journal.resume" => {
                        assert_eq!(params["expected_journal_id"], "p1");
                        journal.clone()
                    }
                    "vm.stop" => {
                        helpers.retain(|vm| vm["vm_id"] != params["vm_id"]);
                        json!({})
                    }
                    "net.detach" => {
                        nets["attachments"] = json!([]);
                        json!({})
                    }
                    "stack.register"
                    | "stack.heartbeat"
                    | "stack.step"
                    | "stack.finish"
                    | "stack.journal.abort"
                    | "controller.unregister"
                    | "ingress.purge"
                    | "dns.records.purge"
                    | "resilience.remove"
                    | "oidc.purge"
                    | "port.purge"
                    | "vm.purge"
                    | "net.delete" => json!({}),
                    other => panic!("unexpected RPC {other}"),
                };
                hook(&req, &mut result);
                writeln!(stream, "{}", json!({"id":req["id"], "result":result})).unwrap();
                calls.push(req);
            }
            calls
        });
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_vzctl"));
        let human = args.contains(&"human");
        cmd.env_clear()
            .env("HOME", self.root.path())
            .env("VZCTL_STATE_DIR", &self.state)
            .args(args)
            .arg("-C")
            .arg(self.config.parent().unwrap());
        if !human {
            cmd.args(["--format", "json"]);
        }
        let result = cmd.output().unwrap();
        drop(UnixStream::connect(&socket));
        let calls = worker.join().unwrap();
        if preview {
            assert_eq!(tree(self.root.path()), before);
        }
        fs::remove_file(&socket).unwrap();
        assert_eq!(result.status.code(), Some(code), "{result:?} {calls:?}");
        let output = if human {
            Value::String(String::from_utf8(result.stdout).unwrap())
        } else {
            serde_json::from_slice(&result.stdout).unwrap()
        };
        Run { output, calls }
    }

    fn preview(&self) -> Run {
        let plan = self.run(&["down", "--purge", "--dry-run", "--progress", "plain"], 0);
        plan.read_only();
        plan
    }
}

#[test]
fn preview_is_read_only_stable_and_lists_vm_disks_owners_and_retained_paths() {
    let lab = Lab::new();
    fs::write(lab.bundle("db").join("dataDisk.raw"), "data").unwrap();
    lab.volume(false);
    let plan = lab.preview();
    assert_eq!(plan.output["dry_run"], true);
    assert_eq!(plan.output["summary"]["changed"], false);
    assert_eq!(plan.output["executable"], true);
    assert_eq!(plan.output["config_revision"].as_str().unwrap().len(), 64);
    assert_eq!(lab.preview().id(), plan.id());
    assert_eq!(plan.id().len(), 64);
    assert_eq!(plan.action("vm", "shop/web")["instance_id"], "instance-web");
    assert_eq!(plan.action("vm", "shop/web")["owner"], "shop:front");
    assert_eq!(plan.action("disk", "dataDisk.raw")["vm_id"], "shop/db");
    assert_eq!(plan.action("disk", "disk.raw")["action"], "delete");
    assert_eq!(plan.action("disk", "disk.raw")["external"], false);
    assert_eq!(plan.action("image", "base")["action"], "keep");
    assert_eq!(plan.action("image", "base")["read_only"], true);
    assert_eq!(plan.action("volume", "share")["action"], "keep");
    assert_eq!(plan.action("network", "lan")["action"], "keep");
    assert_eq!(plan.action("network", "shop/lan")["action"], "delete");
    assert_eq!(
        plan.action("port", "127.0.0.1:5432")["instance_id"],
        "instance-db"
    );
    assert!(!plan.output.to_string().contains("never-print-this"));
    let mut example: Value = serde_json::from_str(
        &plan
            .output
            .to_string()
            .replace(lab.root.path().to_str().unwrap(), "/tmp/lab"),
    )
    .unwrap();
    example["plan_id"] = json!("a".repeat(64));
    let expected: Value = serde_json::from_str(include_str!("golden/down-purge.json")).unwrap();
    assert_eq!(example, expected);
    let human = lab.run(&["down", "--purge", "--dry-run", "--format", "human"], 0);
    human.read_only();
    for expected in [
        plan.id(),
        "instance-web",
        "shop:front",
        "disk.raw",
        "delete vm shop/web",
        "keep volume share",
        "read_only=true",
        "external=true",
    ] {
        assert!(
            human.output.as_str().unwrap().contains(expected),
            "{expected}"
        );
    }
}

#[test]
fn wrong_flag_combinations_cannot_become_real_deletes() {
    let lab = Lab::new();
    for flags in [
        vec!["down", "--dry-run"],
        vec!["down", "--plan-id", &"a".repeat(64)],
        vec!["down", "--purge", "--dry-run", "--plan-id", &"b".repeat(64)],
        vec!["down", "--purge", "--plan-id", "1234"],
        vec![
            "down",
            "--purge",
            "--plan-id",
            &"a".repeat(64),
            "--plan-id",
            &"a".repeat(64),
        ],
    ] {
        assert!(lab.run(&flags, 2).calls.is_empty());
    }
}

#[test]
fn confirmed_purge_is_bound_to_raw_yaml_inventory_helper_network_disk_and_instance() {
    for change in [
        "yaml",
        "cluster",
        "inventory",
        "network",
        "port",
        "helper",
        "instance",
        "disk",
    ] {
        let mut lab = Lab::new();
        let plan = lab.preview();
        match change {
            "yaml" => fs::write(&lab.config, format!("{CONFIG}\n# changed\n")).unwrap(),
            "cluster" => fs::write(lab.state.join("cluster.json"), r#"{"name":"studio"}"#).unwrap(),
            "inventory" => lab.resources[0]["state"] = json!("stopped"),
            "network" => lab.nets["networks"][1]["cidr"] = json!("10.91.0.0/24"),
            "port" => lab.nets["ports"][0]["host_port"] = json!(8080),
            "helper" => lab.helpers[0]["helper_start_us"] = json!(999),
            "instance" => lab.change_vm("web", |m| m["identity"]["instance_id"] = json!("new")),
            "disk" => {
                let disk = lab.bundle("db").join("disk.raw");
                fs::rename(&disk, lab.root.path().join("original")).unwrap();
                fs::write(disk, "replacement").unwrap();
            }
            _ => unreachable!(),
        }
        let failed = lab.run(&["down", "--purge", "--plan-id", plan.id()], 3);
        failed.read_only();
        assert!(failed.output["summary"]["message"]
            .as_str()
            .unwrap()
            .contains("--dry-run"));
        assert!(lab.bundle("db").exists() && lab.bundle("web").exists());
    }
}

#[test]
fn malformed_configuration_after_preview_requires_another_review_without_even_a_lease() {
    let lab = Lab::new();
    let plan = lab.preview();
    fs::write(&lab.config, "invalid: [").unwrap();
    let failed = lab.run(&["down", "--purge", "--plan-id", plan.id()], 3);
    assert!(failed.calls.is_empty());
    assert!(failed.output["summary"]["message"]
        .as_str()
        .unwrap()
        .contains("--dry-run"));
    assert!(lab.bundle("web").exists());
}

#[test]
fn disconnected_external_disk_is_kept_and_reconnection_requires_another_preview() {
    let lab = Lab::new();
    let external = lab.volume(false);
    let plan = lab.preview();
    let disk = plan.output["actions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["external"] == true)
        .unwrap();
    assert_eq!(disk["action"], "keep");
    assert_eq!(disk["instance_id"], "instance-web");
    assert!(disk["path"]
        .as_str()
        .unwrap()
        .ends_with("AB-CD/disks/shop/web-disk-0123abcf.raw"));
    assert_eq!(plan.output["executable"], true);
    fs::create_dir_all(external.parent().unwrap()).unwrap();
    fs::write(&external, "back").unwrap();
    lab.run(&["down", "--purge", "--plan-id", plan.id()], 3)
        .read_only();
    assert_eq!(fs::read_to_string(&external).unwrap(), "back");
    assert!(lab.bundle("web").exists());
    let current = lab.preview();
    assert_ne!(plan.id(), current.id());
    assert!(current.output["actions"]
        .as_array()
        .unwrap()
        .iter()
        .any(|row| row["action"] == "delete" && row["external"] == true));
}

#[test]
fn confirmed_purge_leaves_a_disconnected_external_disk_and_reports_its_path() {
    let lab = Lab::new();
    let volume_file = lab.volume(true);
    let home = lab.root.path().join("mount");
    let disconnected = lab.root.path().join("disconnected");
    fs::rename(&home, &disconnected).unwrap();
    let plan = lab.preview();
    let expected = fs::read_link(lab.bundle("web").join("disk.raw")).unwrap();
    let run = lab.run(&["down", "--purge", "--plan-id", plan.id()], 0);
    assert_eq!(run.output["abandoned_disks"], json!([expected]));
    assert!(!lab.bundle("web").exists());
    fs::rename(&disconnected, &home).unwrap();
    assert_eq!(fs::read_to_string(volume_file).unwrap(), "external");
}

#[test]
fn local_inventory_preserves_foreign_instances_and_blocks_unrecorded_stack_orphans() {
    let lab = Lab::new();
    let path = lab.bundle("manual");
    fs::create_dir_all(&path).unwrap();
    fs::write(path.join("disk.raw"), "never delete").unwrap();
    fs::write(
        path.join("vm.json"),
        json!({
            "vm_id":"shop/manual","managed-by":"manual","identity":{"instance_id":"foreign"}
        })
        .to_string(),
    )
    .unwrap();
    let plan = lab.preview();
    assert_eq!(plan.action("vm", "shop/manual")["action"], "keep");
    assert_eq!(plan.action("vm", "shop/manual")["owner"], "manual");
    lab.change_vm("manual", |vm| {
        vm["managed-by"] = json!("vzctl");
        vm["labels"] = json!({"stack_id":"shop:front"});
    });
    let blocked = lab.preview();
    assert_eq!(blocked.action("vm", "shop/manual")["action"], "unresolved");
    lab.run(&["down", "--purge", "--plan-id", plan.id()], 3)
        .read_only();
    assert_eq!(
        fs::read_to_string(path.join("disk.raw")).unwrap(),
        "never delete"
    );
}

#[test]
fn unverified_disks_owners_and_runtime_are_reported_and_block_even_direct_purge() {
    for case in [
        "removed",
        "not-managed",
        "wrong-stack",
        "owner",
        "unrecorded",
        "attachment",
        "manual-attachment",
        "foreign-port",
        "network-label",
        "foreign-runtime",
        "instance",
        "link",
        "undeclared",
        "path",
        "missing",
        "base",
        "shared-base",
        "writable-base",
        "data",
        "no-helper-path",
        "external",
        "other-disk",
        "unreachable-file",
        "missing-directory",
        "without-manifest",
        "hard-link",
    ] {
        let mut lab = Lab::new();
        let db = lab.bundle("db");
        let disk = db.join("disk.raw");
        match case {
            "removed" => fs::write(
                &lab.config,
                CONFIG
                    .lines()
                    .filter(|l| !l.contains("web:"))
                    .collect::<Vec<_>>()
                    .join("\n"),
            )
            .unwrap(),
            "not-managed" => lab.change_vm("db", |m| m["managed-by"] = json!("manual")),
            "wrong-stack" => {
                lab.change_vm("db", |m| m["labels"] = json!({"stack_id":"shop:other"}))
            }
            "owner" => lab.resources[0]["labels"]["project"] = json!("other"),
            "unrecorded" => {
                lab.resources.remove(0);
            }
            "attachment" => lab.nets["attachments"][0]["stack"] = json!("shop:other"),
            "foreign-port" => lab.nets["ports"][0]["stack"] = json!("shop:other"),
            "manual-attachment" => {
                lab.nets["attachments"][0]["labels"] = json!({"managed-by":"manual"})
            }
            "network-label" => lab.nets["networks"][1]["labels"]["project"] = json!("elsewhere"),
            "foreign-runtime" => lab.helpers[0]["bundle"] = json!(lab.bundle("web")),
            "instance" => lab.change_vm("db", |m| m["identity"]["instance_id"] = Value::Null),
            "link" => {
                let other = lab.root.path().join("unrelated");
                fs::rename(&db, &other).unwrap();
                symlink(other, &db).unwrap();
            }
            "undeclared" => fs::write(db.join("unknown.raw"), "unmanaged").unwrap(),
            "path" => lab.change_vm("db", |m| {
                m["disks"]["root"]["path"] = json!(lab.bundle("web").join("disk.raw"))
            }),
            "missing" => fs::remove_file(disk).unwrap(),
            "unreachable-file" => fs::remove_file(lab.volume(true)).unwrap(),
            "missing-directory" => {
                lab.volume(false);
                fs::create_dir(lab.root.path().join("mount")).unwrap();
            }
            "without-manifest" => fs::remove_file(db.join("vm.json")).unwrap(),
            "hard-link" => fs::hard_link(disk, lab.root.path().join("unexpected-link")).unwrap(),
            "base" => lab.change_vm("db", |m| m["base"]["path"] = json!(disk)),
            "shared-base" => lab.change_vm("web", |m| m["base"]["path"] = json!(disk)),
            "writable-base" => lab.change_vm("db", |m| m["base"]["read_only"] = json!(false)),
            "data" => lab.change_vm("db", |m| m["disks"]["root"] = json!("disk.raw")),
            "no-helper-path" => lab.helpers[0]["bundle"] = Value::Null,
            "external" => {
                fs::remove_file(&disk).unwrap();
                symlink(lab.state.join("images/base.raw"), disk).unwrap();
            }
            "other-disk" => {
                lab.volume(true);
                fs::remove_file(&disk).unwrap();
                symlink(
                    lab.state
                        .join("volumes/AB-CD/disks/shop/web-disk-0123abcf.raw"),
                    disk,
                )
                .unwrap();
            }
            _ => unreachable!(),
        }
        let plan = lab.preview();
        assert_eq!(plan.output["executable"], false, "{case}");
        assert!(plan.output["actions"]
            .as_array()
            .unwrap()
            .iter()
            .any(|a| a["action"] == "unresolved"));
        lab.run(&["down", "--purge"], 3).read_only();
        assert!(db.exists() && lab.bundle("web").exists());
        assert_eq!(
            fs::read(lab.state.join("images/base.raw")).unwrap(),
            b"base"
        );
    }
}

#[test]
fn retained_vm_stays_out_of_purge_even_when_the_yaml_moves_it_back() {
    for moved_back in [false, true] {
        let mut lab = Lab::new();
        lab.resources[1]["kind"] = json!("remote_vm");
        lab.helpers.pop();
        fs::write(lab.bundle("web").join("moved-away"), []).unwrap();
        if !moved_back {
            fs::write(
                &lab.config,
                CONFIG.replace("web: { host: macbook", "web: { host: studio"),
            )
            .unwrap();
        }
        let plan = lab.preview();
        assert_eq!(plan.action("vm", "shop/web")["action"], "keep");
        assert_eq!(plan.action("vm", "shop/db")["action"], "delete");
        let run = lab.run(&["down", "--purge", "--plan-id", plan.id()], 0);
        assert!(run.calls.iter().all(|r| r["params"]["vm_id"] != "shop/web"));
        assert_eq!(
            fs::read(lab.bundle("web").join("disk.raw")).unwrap(),
            b"shop/web"
        );
        assert!(!lab.bundle("db").exists());
    }
}

#[test]
fn changed_instance_under_all_locks_fails_before_the_first_stop_or_edge_cleanup() {
    for phase in ["before-lease", "after-lease", "last-rpc"] {
        let lab = Lab::new();
        let plan = lab.preview();
        let state = lab.state.clone();
        let mut inspected = 0;
        let result = lab.execute(
            &["down", "--purge", "--plan-id", plan.id()],
            3,
            move |request, _| {
                if request["method"] == "stack.inspect" {
                    inspected += 1;
                }
                if (phase == "before-lease"
                    && inspected == 2
                    && request["method"] == "stack.inspect")
                    || (phase == "after-lease" && request["method"] == "stack.heartbeat")
                    || (phase == "last-rpc" && inspected == 3 && request["method"] == "port.list")
                {
                    for key in ["db", "web"] {
                        let lock = state.join(format!("vm-locks/shop%2F{key}.lock"));
                        assert!(fs::File::open(lock).unwrap().try_lock().is_err());
                    }
                    let path = state.join("vms/shop/db/vm.json");
                    let text = fs::read_to_string(&path).unwrap();
                    fs::write(path, text.replace("instance-db", "new-db")).unwrap();
                }
            },
        );
        assert!(!result.methods().iter().any(|m| matches!(
            *m,
            "vm.stop"
                | "vm.purge"
                | "stack.step"
                | "controller.unregister"
                | "net.detach"
                | "net.delete"
        )));
        assert_eq!(
            result.methods().contains(&"stack.begin"),
            phase != "before-lease"
        );
        assert_eq!(
            result.methods().contains(&"stack.journal.abort"),
            phase != "before-lease"
        );
        assert!(lab.bundle("db").exists() && lab.bundle("web").exists());
    }
}

#[test]
fn old_supervisor_or_manifest_change_at_first_checkpoint_cannot_trigger_cleanup() {
    for drops_binding in [true, false] {
        let lab = Lab::new();
        let plan = lab.preview();
        let manifest = lab.bundle("db").join("vm.json");
        let result = lab.execute(
            &["down", "--purge", "--plan-id", plan.id()],
            if drops_binding { 5 } else { 3 },
            move |request, response| {
                if drops_binding && request["method"] == "stack.begin" {
                    response["payload"] = json!(r#"{"mode":"down","purge":true}"#);
                }
                if !drops_binding
                    && request["method"] == "stack.step"
                    && request["params"]["status"] == "running"
                {
                    let text = fs::read_to_string(&manifest).unwrap();
                    fs::write(&manifest, text.replace("instance-db", "new-db")).unwrap();
                }
            },
        );
        assert!(result.methods().iter().all(|method| matches!(
            *method,
            "stack.inspect"
                | "vm.list"
                | "net.list"
                | "port.list"
                | "stack.begin"
                | "stack.heartbeat"
                | "stack.step"
                | "stack.journal.abort"
        )));
        assert_eq!(
            result.methods().contains(&"stack.journal.abort"),
            drops_binding
        );
        assert!(lab.bundle("db").exists() && lab.bundle("web").exists());
    }
}

#[test]
fn confirmed_purge_hard_stops_in_reverse_order_and_only_removes_confirmed_files() {
    let lab = Lab::new();
    let external = lab.volume(true);
    let plan = lab.preview();
    let run = lab.run(&["down", "--purge", "--plan-id", plan.id()], 0);
    assert_eq!(run.id(), plan.id());
    assert_eq!(run.output["actions"], plan.output["actions"]);
    assert_eq!(run.output["dry_run"], false);
    let stops = run
        .calls
        .iter()
        .filter(|r| r["method"] == "vm.stop")
        .map(|r| {
            assert_eq!(r["params"]["force"], true);
            r["params"]["vm_id"].as_str().unwrap()
        })
        .collect::<Vec<_>>();
    assert_eq!(stops, ["shop/web", "shop/db"]);
    let deletes = run
        .calls
        .iter()
        .filter(|r| r["method"] == "net.delete")
        .collect::<Vec<_>>();
    assert_eq!(deletes.len(), 1);
    assert_eq!(deletes[0]["params"]["name"], "shop/lan");
    assert!(!lab.bundle("db").exists() && !lab.bundle("web").exists() && !external.exists());
    assert_eq!(
        fs::read(lab.state.join("images/base.raw")).unwrap(),
        b"base"
    );
    assert_eq!(
        fs::read(lab.config.parent().unwrap().join("share/host.txt")).unwrap(),
        b"keep"
    );
    assert_eq!(fs::read_to_string(&lab.config).unwrap(), CONFIG);
    assert!(!run.methods().contains(&"stack.register"));
}

#[test]
fn ordinary_down_stops_gracefully_and_keeps_all_data() {
    let lab = Lab::new();
    let run = lab.run(&["down"], 0);
    assert_eq!(
        run.calls
            .iter()
            .filter(|r| r["method"] == "vm.stop")
            .count(),
        2
    );
    assert!(run.calls.iter().all(|r| r["params"]["force"] != true));
    assert!(!run.methods().contains(&"vm.purge"));
    assert!(lab.bundle("db").exists() && lab.bundle("web").exists());
}

#[test]
fn resume_never_authorizes_a_recreated_instance_or_expands_the_original_plan() {
    let mut lab = Lab::new();
    let path = lab.bundle("db").join("vm.json");
    let original = fs::read_to_string(&path).unwrap();
    let run = lab.execute(&["down", "--purge"], 3, move |request, _| {
        if request["method"] == "stack.step"
            && request["params"]["step"] == "stop_helpers"
            && request["params"]["status"] == "running"
        {
            let text = fs::read_to_string(&path).unwrap();
            fs::write(&path, text.replace("instance-db", "recreated-db")).unwrap();
        }
    });
    assert!(!run.methods().contains(&"vm.stop"));
    let begin = run
        .calls
        .iter()
        .find(|r| r["method"] == "stack.begin")
        .unwrap();
    let payload = begin["params"].to_string();
    lab.journal = json!({"id":"p1","payload":payload,"step":"stop_helpers"});
    let args = ["apply", "--resume", "--journal-id", "p1"];
    let rejected = lab.run(&args, 5);
    rejected.read_only();
    assert!(rejected.output["summary"]["message"]
        .as_str()
        .unwrap()
        .contains("--dry-run"));

    // After an interruption already removed targets need no new approval.
    fs::write(lab.bundle("db").join("vm.json"), original).unwrap();
    fs::remove_dir_all(lab.bundle("web")).unwrap();
    lab.helpers.clear();
    lab.nets["attachments"] = json!([]);
    lab.journal["step"] = json!("destroy_managed");
    let resumed = lab.run(&args, 0);
    assert!(resumed.methods().contains(&"stack.journal.resume"));
    assert!(!resumed.methods().contains(&"vm.stop"));
    assert!(!resumed
        .calls
        .iter()
        .any(|r| r["params"]["vm_id"] == "shop/web"));
    assert!(!lab.bundle("db").exists());
}
