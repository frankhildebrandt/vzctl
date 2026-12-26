//! Only synthetic checkouts and state. No daemon, VM, Git or Docker commands.
use ipnet::Ipv4Net;
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::os::unix::fs::symlink;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};

const YAML: &str = "hypernetwork.config.yaml";
const EXAMPLE: &str = include_str!("../../../examples/stack-fork/hypernetwork.config.yaml");
const SECRET: &str = "do-not-export-this-fixture-credential";

struct Lab {
    root: tempfile::TempDir,
    source: PathBuf,
    target: PathBuf,
    state: PathBuf,
}

impl Lab {
    fn new() -> Self {
        let root = tempfile::tempdir_in("/private/tmp").unwrap();
        let source = root.path().join("work/lab");
        let target = root.path().join("work/feature");
        let state = root.path().join("state");
        fs::create_dir_all(&source).unwrap();
        fs::write(source.join(YAML), EXAMPLE).unwrap();
        Self {
            root,
            source,
            target,
            state,
        }
    }

    fn set(&self, edit: impl FnOnce(&mut Value)) {
        let mut document: Value = serde_yaml::from_str(EXAMPLE).unwrap();
        edit(&mut document["spec"]);
        fs::write(
            self.source.join(YAML),
            serde_yaml::to_string(&document).unwrap(),
        )
        .unwrap();
    }

    fn command(&self) -> Command {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_vzctl"));
        cmd.env("VZCTL_STATE_DIR", &self.state)
            .current_dir(self.source.parent().unwrap());
        cmd
    }

    fn fork(&self) -> Command {
        let mut cmd = self.command();
        cmd.args([
            "stack",
            "fork",
            "-C",
            "lab",
            "--name",
            "feature-x",
            "--output",
            "feature",
        ]);
        cmd
    }

    fn run(&self, args: &[&str], code: i32) -> Value {
        let output = self
            .fork()
            .args(args)
            .args(["--format", "json"])
            .output()
            .unwrap();
        envelope(output, code)
    }

    fn verify(&self) -> Value {
        let validated = self
            .command()
            .args(["validate", "-C", "feature", "--format", "json"])
            .output()
            .unwrap();
        assert!(validated.status.success(), "{validated:?}");
        let bytes = fs::read_to_string(self.target.join(YAML)).unwrap();
        assert!(!bytes.contains(SECRET));
        serde_yaml::from_str(&bytes).unwrap()
    }

    fn fails(&self, path: &str) {
        for args in [&["--dry-run"][..], &[]] {
            let error = self.run(args, 3);
            assert_eq!(error["errors"][0]["path"], path, "{error}");
            assert!(!self.target.join(YAML).exists());
        }
    }

    fn with_registry(
        &self,
        mut reply: impl FnMut(&str, usize) -> Value + Send,
        args: &[&str],
        code: i32,
    ) -> (Value, Vec<String>) {
        fs::create_dir_all(&self.state).unwrap();
        let socket = self.state.join("vz.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        std::thread::scope(|scope| {
            let server = scope.spawn(|| {
                let mut calls = vec![];
                let mut round = 0;
                for stream in listener.incoming() {
                    let mut stream = stream.unwrap();
                    let mut line = String::new();
                    if BufReader::new(&stream).read_line(&mut line).unwrap() == 0 {
                        break;
                    }
                    let req: Value = serde_json::from_str(&line).unwrap();
                    assert_eq!(req["params"], json!({}));
                    let method = req["method"].as_str().unwrap();
                    calls.push(method.to_string());
                    if method == "stacks.list" {
                        round += 1;
                    }
                    let result = reply(method, round);
                    let response = json!({"jsonrpc":"2.0","id":req["id"],"result": result});
                    stream
                        .write_all(format!("{response}\n").as_bytes())
                        .unwrap();
                }
                calls
            });
            let output = self
                .fork()
                .args(args)
                .args(["--format", "json"])
                .output()
                .unwrap();
            // End the fixture with an empty connection, even after early CLI errors.
            drop(UnixStream::connect(socket).unwrap());
            (envelope(output, code), server.join().unwrap())
        })
    }
}

fn envelope(output: Output, code: i32) -> Value {
    assert!(!String::from_utf8_lossy(&output.stdout).contains(SECRET));
    assert!(!String::from_utf8_lossy(&output.stderr).contains(SECRET));
    assert_eq!(output.status.code(), Some(code), "{output:?}");
    let json: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(json["command"], "stack.fork");
    assert_eq!(json["apiVersion"], "vzctl.dev/v1");
    assert_eq!(json["exit_code"], code);
    json
}

fn proposed<'a>(preview: &'a Value, path: &str) -> &'a str {
    let changes = preview["changes"].as_array().unwrap();
    changes.iter().find(|c| c["path"] == path).unwrap()["to"]
        .as_str()
        .unwrap()
}

fn names(dir: &Path) -> BTreeSet<String> {
    fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().file_name().to_str().unwrap().to_string())
        .collect()
}

#[test]
fn preview_is_read_only_and_creation_only_publishes_valid_independent_yaml() {
    let lab = Lab::new();
    let source = format!("# {SECRET}\n{EXAMPLE}");
    fs::write(lab.source.join(YAML), &source).unwrap();
    for file in [
        "hypernetwork.lock.json",
        ".hypernetwork.config.yaml.lock",
        "disk.raw",
        "private.key",
        ".env",
    ] {
        fs::write(lab.source.join(file), SECRET).unwrap();
    }
    let before = names(&lab.source);
    let preview = lab.run(&["--dry-run"], 0);
    assert_eq!(preview["dry_run"], true);
    assert_eq!(preview["registry_checked"], false);
    assert!(!lab.target.exists());
    assert!(!lab.state.exists());
    let human = lab.fork().arg("--dry-run").output().unwrap();
    assert!(human.status.success());
    let text = String::from_utf8(human.stdout).unwrap();
    for field in [
        "lab -> feature-x",
        "lab.vz.test -> feature-x.vz.test",
        "10.80.2.0/25 -> ",
        "10.80.2.10 -> ",
        "8080 -> ",
    ] {
        assert!(text.contains(field), "{text}");
    }
    assert!(!text.contains(SECRET));
    assert!(!lab.target.exists());
    let created = lab.run(&[], 0);
    assert_eq!(created["dry_run"], false);
    assert_eq!(created["changes"], preview["changes"]);
    let doc = lab.verify();
    let target = &doc["spec"];
    assert_eq!(doc["metadata"]["name"], "feature-x");
    assert_eq!(target["project"], "feature-x");
    assert_eq!(target["domain"], "feature-x.vz.test");
    assert_eq!(target["dns"]["hostListen"], "127.0.0.1:15353");
    let original: Value = serde_yaml::from_str(EXAMPLE).unwrap();
    for field in ["routes", "policies", "images"] {
        assert_eq!(target[field], original["spec"][field]);
    }
    assert_eq!(target["vms"]["web"]["dependsOn"], json!(["router"]));
    let lan: Ipv4Net = proposed(&preview, "$.spec.networks.lan.cidr")
        .parse()
        .unwrap();
    let dmz: Ipv4Net = proposed(&preview, "$.spec.networks.dmz.cidr")
        .parse()
        .unwrap();
    assert_eq!((lan.prefix_len(), dmz.prefix_len()), (24, 25));
    assert!(!lan.contains(&dmz.network()));
    for network in [lan, dmz] {
        assert!(!network.contains(&"10.80.0.2".parse::<std::net::Ipv4Addr>().unwrap()));
        assert!(!network.contains(&"10.80.2.2".parse::<std::net::Ipv4Addr>().unwrap()));
    }
    let web = proposed(&preview, "$.spec.vms.web.networks[0].ip");
    assert_eq!(target["vms"]["web"]["networks"][0]["ip"], web);
    assert_eq!(
        u32::from(web.parse::<std::net::Ipv4Addr>().unwrap()),
        u32::from(dmz.network()) + 10
    );
    let port = proposed(&preview, "$.spec.ports[0]");
    let ssh = proposed(&preview, "$.spec.vms.web.ports[0]");
    let oidc = proposed(&preview, "$.spec.oidc.listen");
    let https = proposed(&preview, "$.spec.ingress.httpsPort");
    let http = proposed(&preview, "$.spec.ingress.httpPort");
    let host_ports = [port, ssh, oidc, http, https].map(|s| s.parse::<u16>().unwrap());
    assert_eq!(BTreeSet::from(host_ports).len(), 5);
    for used in [80, 443, 5556, 8080, 2222, 18080, 18443, 15353] {
        assert!(!host_ports.contains(&used));
    }
    assert_eq!(target["ports"][0], format!("{port}:web:80"));
    assert_eq!(
        target["vms"]["web"]["ports"][0],
        format!("127.0.0.1:{ssh}:22")
    );
    assert_eq!(target["ingress"]["hostAliases"], false);
    assert_eq!(
        target["ingress"]["routes"][0]["host"],
        "web.svc.feature-x.vz.test"
    );
    assert_eq!(target["ingress"]["routes"][1]["to"], format!("oidc:{oidc}"));
    assert_eq!(
        target["oidc"]["issuer"],
        format!("https://auth.svc.feature-x.vz.test:{https}")
    );
    assert_eq!(target["oidc"]["listen"], format!("127.0.0.1:{oidc}"));
    let probes = &target["observability"]["probes"];
    assert_eq!(
        probes[0]["target"],
        format!("https://web.svc.feature-x.vz.test:{https}/health")
    );
    assert_eq!(probes[1]["target"], format!("127.0.0.1:{ssh}"));
    assert_eq!(probes[2]["target"], "web.dmz.feature-x.vz.test");
    assert_eq!(probes[3]["target"], format!("{web}:80"));
    assert_eq!(fs::read_to_string(lab.source.join(YAML)).unwrap(), source);
    assert_eq!(names(&lab.source), before);
    assert_eq!(
        names(&lab.target),
        BTreeSet::from([YAML.into(), ".hypernetwork.config.yaml.lock".into()])
    );
    assert_eq!(
        fs::metadata(lab.target.join(".hypernetwork.config.yaml.lock"))
            .unwrap()
            .len(),
        0
    );
    assert!(!lab.state.exists());
}

#[test]
fn registered_stopped_stacks_runtime_and_local_siblings_reserve_ranges_and_ports() {
    let lab = Lab::new();
    let registered = lab.root.path().join("elsewhere/stopped");
    fs::create_dir_all(&registered).unwrap();
    fs::write(
        registered.join(YAML),
        EXAMPLE
            .replace("lab", "stopped")
            .replace("10.80.0.", "10.0.0.")
            .replace("8080:", "8081:"),
    )
    .unwrap();
    let adjacent = lab.source.with_file_name("unregistered");
    fs::create_dir(&adjacent).unwrap();
    fs::write(
        adjacent.join(YAML),
        EXAMPLE
            .replace("lab", "nearby")
            .replace("10.80.0.", "10.0.1.")
            .replace("8080:", "8082:"),
    )
    .unwrap();
    let (preview, calls) = lab.with_registry(
        |method, _| match method {
            "stacks.list" => json!({"stacks":[
                {"id":"feature-x","name":"feature-x","path":registered},
                {"id":"different","name":"label","path":lab.source}
            ]}),
            "net.list" => json!({"networks":[{"project":"other","cidr":"10.0.2.0/23"}]}),
            "port.list" => json!({"ports":[{"host_port":8083},{"host_port":26443}]}),
            "vm.list" => json!([{"vm_id":"other/web","state":"running"}]),
            _ => panic!("unexpected RPC {method}"),
        },
        &[],
        0,
    );
    assert_eq!(
        calls,
        ["stacks.list", "net.list", "port.list", "vm.list"].repeat(2)
    );
    assert_eq!(preview["registry_checked"], true);
    for key in ["lan", "dmz"] {
        let chosen: Ipv4Net = proposed(&preview, &format!("$.spec.networks.{key}.cidr"))
            .parse()
            .unwrap();
        assert!(!"10.0.0.0/22"
            .parse::<Ipv4Net>()
            .unwrap()
            .contains(&chosen.network()));
    }
    assert!(!["8081", "8082", "8083"].contains(&proposed(&preview, "$.spec.ports[0]")));
    assert_ne!(proposed(&preview, "$.spec.ingress.httpsPort"), "8443");
    lab.verify();
}

#[test]
fn mac_listener_is_not_reused_for_a_forward() {
    let lab = Lab::new();
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let busy = listener.local_addr().unwrap().port();
    lab.set(|s| s["ports"] = json!([format!("{}:web:80", busy - 1)]));
    let preview = lab.run(&["--dry-run"], 0);
    assert_ne!(proposed(&preview, "$.spec.ports[0]"), busy.to_string());
    assert!(!lab.target.exists());
}

#[test]
fn publication_rechecks_occupancy_and_fails_closed_when_registry_is_unavailable() {
    let lab = Lab::new();
    let (result, _) = lab.with_registry(
        |method, round| match method {
            "stacks.list" => json!({"stacks":[]}),
            "net.list" => json!({"networks":[]}),
            "port.list" => json!({"ports":[]}),
            "vm.list" if round == 1 => json!([]),
            "vm.list" => json!([{"vm_id":"feature-x/stopped"}]),
            _ => panic!("unexpected RPC {method}"),
        },
        &[],
        3,
    );
    assert_eq!(result["errors"][0]["path"], "$.spec.project");
    assert!(!lab.target.exists());
    let offline = Lab::new();
    fs::create_dir(&offline.state).unwrap();
    fs::write(offline.state.join("state.sqlite"), SECRET).unwrap();
    offline.run(&[], 10);
    assert!(!offline.target.exists());
    let malformed = Lab::new();
    let (_, calls) = malformed.with_registry(|_, _| json!(SECRET), &["--dry-run"], 10);
    assert_eq!(calls, ["stacks.list"]);
    assert!(!malformed.target.exists());
}

#[test]
fn source_conflicts_and_unresolved_references_are_path_specific() {
    for (from, to, path) in [
        ("10.80.0.0/24", "10.80.0.0/22", "$.spec.networks.lan.cidr"),
        (
            "127.0.0.1:2222:22",
            "127.0.0.1:8080:22",
            "$.spec.vms.web.ports[0]",
        ),
        ("oidc:5556", "oidc:5557", "$.spec.ingress.routes[1].to"),
        (
            "web.dmz.lab.vz.test",
            "missing.dmz.lab.vz.test",
            "$.spec.observability.probes[2].target",
        ),
        (
            "10.80.2.10:80",
            "10.80.2.99:80",
            "$.spec.observability.probes[3].target",
        ),
        ("via: router", "via: unknown", "$.spec.policies[0].via"),
        ("127.0.0.1:5556", "127.0.0.1:8080", "$.spec.oidc.listen"),
    ] {
        let lab = Lab::new();
        fs::write(lab.source.join(YAML), EXAMPLE.replace(from, to)).unwrap();
        lab.fails(path);
        assert!(!lab.target.exists());
    }
}

#[test]
fn existing_files_and_dangling_links_are_never_replaced() {
    let lab = Lab::new();
    fs::create_dir(&lab.target).unwrap();
    let redirected = lab.source.join("must-not-be-created");
    symlink(
        &redirected,
        lab.target.join(".hypernetwork.config.yaml.lock"),
    )
    .unwrap();
    lab.fails("--output");
    assert!(!redirected.exists());
    for link in [false, true] {
        let lab = Lab::new();
        fs::create_dir(&lab.target).unwrap();
        let file = lab.target.join(YAML);
        if link {
            symlink("missing.yaml", &file).unwrap();
        } else {
            fs::write(&file, SECRET).unwrap();
        }
        for args in [&["--dry-run"][..], &[]] {
            assert_eq!(lab.run(args, 3)["errors"][0]["path"], "--output");
        }
        assert_eq!(names(&lab.target), BTreeSet::from([YAML.into()]));
        if link {
            assert_eq!(fs::read_link(file).unwrap(), Path::new("missing.yaml"));
        } else {
            assert_eq!(fs::read_to_string(file).unwrap(), SECRET);
        }
    }
}

#[test]
fn simultaneous_writers_publish_one_complete_configuration() {
    let lab = Lab::new();
    let children = ["blue", "green"].map(|project| {
        lab.command()
            .args([
                "stack", "fork", "--name", project, "--output", "feature", "-C", "lab", "--format",
                "json",
            ])
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap()
    });
    let mut winners = Vec::new();
    for child in children {
        let output = child.wait_with_output().unwrap();
        if output.status.success() {
            winners.push(envelope(output, 0)["project"].clone());
        } else {
            envelope(output, 3);
        }
    }
    assert_eq!(winners, [lab.verify()["spec"]["project"].clone()]);
}

#[test]
fn separate_checkout_keeps_relative_paths_and_does_not_copy_input_files() {
    let lab = Lab::new();
    lab.set(|s| {
        s["sources"] = json!({"app":{"path":"./app"}, "managed":{"url":"git@github.com:org/demo.git", "branch":"main"}});
        s["volumes"] = json!({"data":"./data"});
        s["vms"]["web"]["cloudInit"] = json!("cloud/seed.yaml");
        s["vms"]["web"]["mounts"] = json!([{"source":"data","target":"/data"}]);
    });
    for dir in [&lab.source, &lab.target] {
        fs::create_dir_all(dir.join("app")).unwrap();
        fs::create_dir_all(dir.join("data")).unwrap();
    }
    fs::create_dir_all(lab.source.join("cloud")).unwrap();
    fs::write(lab.source.join("cloud/seed.yaml"), SECRET).unwrap();
    fs::write(lab.source.join("data/private.key"), SECRET).unwrap();
    lab.fails("$.spec.vms.web.cloudInit");
    assert!(!lab.target.join("cloud").exists());
    fs::create_dir_all(lab.target.join("cloud")).unwrap();
    fs::hard_link(
        lab.source.join("cloud/seed.yaml"),
        lab.target.join("cloud/seed.yaml"),
    )
    .unwrap();
    lab.fails("$.spec.vms.web.cloudInit");
    fs::remove_file(lab.target.join("cloud/seed.yaml")).unwrap();
    fs::write(lab.target.join("cloud/seed.yaml"), "#cloud-config\n").unwrap();
    let existing_lock = lab.target.join("hypernetwork.lock.json");
    fs::write(&existing_lock, SECRET).unwrap();
    lab.run(&["--dry-run"], 0);
    assert_eq!(fs::read_to_string(&existing_lock).unwrap(), SECRET);
    lab.run(&[], 0);
    assert_eq!(fs::read_to_string(existing_lock).unwrap(), SECRET);
    let doc = lab.verify();
    assert_eq!(doc["spec"]["vms"]["web"]["cloudInit"], "cloud/seed.yaml");
    assert_eq!(doc["spec"]["volumes"]["data"], "./data");
    assert_eq!(doc["spec"]["sources"]["app"]["path"], "./app");
    assert!(names(&lab.target.join("data")).is_empty());
    assert_eq!(
        fs::read_to_string(lab.target.join("cloud/seed.yaml")).unwrap(),
        "#cloud-config\n"
    );
    assert!(!lab.state.exists());
}

#[test]
fn source_symlinks_and_traversal_cannot_reuse_the_original_worktree() {
    let lab = Lab::new();
    fs::create_dir_all(&lab.target).unwrap();
    fs::create_dir_all(lab.source.join("app")).unwrap();
    symlink(lab.source.join("app"), lab.target.join("app")).unwrap();
    for path in ["./app", "../lab/app"] {
        lab.set(|s| s["sources"] = json!({"repo":{"path":path}}));
        lab.fails("$.spec.sources.repo.path");
    }
    assert_eq!(names(&lab.target), BTreeSet::from(["app".into()]));
}

#[test]
fn writable_external_mount_requires_an_explicit_independent_directory() {
    let lab = Lab::new();
    let shared = lab.root.path().join("shared");
    fs::create_dir_all(&shared).unwrap();
    fs::create_dir_all(lab.state.join("config")).unwrap();
    fs::write(
        lab.state.join("config/volume-allowlist"),
        shared.to_str().unwrap(),
    )
    .unwrap();
    lab.set(|s| {
        s["volumes"] = json!({"data":shared,"docs":shared});
        s["vms"]["web"]["mounts"] = json!([
            {"source":"data","target":"/data"},
            {"source":"docs","target":"/docs","readOnly":true}
        ]);
    });
    lab.fails("$.spec.volumes.data");
    assert!(!lab.target.exists());
    fs::create_dir_all(lab.target.join("own")).unwrap();
    symlink(&shared, lab.target.join("alias")).unwrap();
    lab.run(&["--volume", "data=alias"], 3);
    lab.run(&["--volume", "unknown=own"], 3);
    let preview = lab.run(&["--volume", "data=./own", "--dry-run"], 0);
    assert!(preview["notes"].to_string().contains("shared read-only"));
    assert!(!lab.target.join(YAML).exists());
    lab.run(&["--volume", "data=./own"], 0);
    let doc = lab.verify();
    assert_eq!(doc["spec"]["volumes"]["data"], "./own");
    assert_eq!(doc["spec"]["volumes"]["docs"], json!(shared));
    assert_eq!(doc["spec"]["vms"]["web"]["mounts"][1]["readOnly"], true);
}

#[test]
fn oidc_and_debug_references_use_target_files_never_export_secrets() {
    let lab = Lab::new();
    lab.set(|s| {
        s["oidc"] = json!({"mode":"embedded","issuer":"https://auth.svc.lab.vz.test", "passwordFile":"secrets/passwords",
            "uplink":{"type":"oidc","issuer":"https://login.example.test","clientID":"dev","clientSecretFile":"host"}});
        s["observability"]["dataSources"] = json!({
            "postgres":{"default":"app","via":"web","entries":{"app":{"host":"web.dmz.lab.vz.test","port":5432,
                "database":"example","user":"readonly","passwordFile":"secrets/database"}}},
            "nats":{"default":"app","via":"web","entries":{"app":{"host":"10.80.2.10","port":4222,"tokenFile":"secrets/nats"}}}
        });
    });
    fs::create_dir_all(lab.source.join("secrets")).unwrap();
    fs::create_dir_all(lab.state.join("config")).unwrap();
    fs::write(lab.state.join("config/oidc-uplink.yaml"), SECRET).unwrap();
    for name in ["passwords", "database", "nats"] {
        fs::write(lab.source.join("secrets").join(name), SECRET).unwrap();
    }
    lab.fails("$.spec.oidc.passwordFile");
    assert!(!lab.target.exists());
    fs::create_dir_all(lab.target.join("secrets")).unwrap();
    symlink(
        lab.source.join("secrets/passwords"),
        lab.target.join("secrets/passwords"),
    )
    .unwrap();
    lab.fails("$.spec.oidc.passwordFile");
    fs::remove_file(lab.target.join("secrets/passwords")).unwrap();
    for name in ["passwords", "database", "nats"] {
        fs::write(lab.target.join("secrets").join(name), "separate").unwrap();
    }
    let report = lab.run(&[], 0);
    let doc = lab.verify();
    assert_eq!(doc["spec"]["oidc"]["uplink"]["clientSecretFile"], "host");
    assert_eq!(doc["spec"]["oidc"]["passwordFile"], "secrets/passwords");
    let sources = &doc["spec"]["observability"]["dataSources"];
    assert_eq!(
        sources["postgres"]["entries"]["app"]["host"],
        "web.dmz.feature-x.vz.test"
    );
    assert_eq!(
        sources["nats"]["entries"]["app"]["host"],
        proposed(&report, "$.spec.vms.web.networks[0].ip")
    );
    assert_eq!(
        fs::read_to_string(lab.target.join("secrets/passwords")).unwrap(),
        "separate"
    );
    assert!(!lab.state.join("projects").exists());
}

#[test]
fn potentially_secret_material_is_neither_published_nor_printed_on_error() {
    let lab = Lab::new();
    lab.set(|s| s["images"]["base"]["from"] = json!(format!("https://user:{SECRET}@example.test")));
    lab.fails("$.spec.images.base.from");
    lab.set(|s| s["oidc"]["users"][0]["clientSecret"] = json!(SECRET));
    lab.fails("$.spec.oidc.users[0]");
    lab.set(|s| {
        s["sources"] =
            json!({"self":{"path":".","hooks":{"preApply":[format!("export TOKEN={SECRET}")]}}})
    });
    lab.fails("$.spec.sources.self.hooks");
    lab.set(|s| s["oidc"] = json!({"issuer":"https://auth.svc.lab.vz.test","uplink":{"clientSecretFile":"../other/secret"}}));
    lab.fails("$.spec.oidc.uplink.clientSecretFile");
    lab.set(|s| {
        s["oidc"] =
            json!({"issuer":"https://auth.svc.lab.vz.test","uplink":{"clientSecret":SECRET}})
    });
    lab.fails("$.spec.oidc.uplink.clientSecret");
    lab.set(|s| {
        s["oidc"]["users"][0]["role"] =
            json!(format!("-----BEGIN OPENSSH PRIVATE KEY-----\n{SECRET}"))
    });
    lab.fails("$.spec.oidc.users[0].role");
    lab.set(|s| {
        s["observability"]["probes"][0]["target"] =
            json!(format!("https://example.test/health?token={SECRET}"))
    });
    lab.fails("$.spec.observability.probes[0].target");
    lab.set(|s| s["sources"] = json!({"self":{"url":format!("https://{SECRET}@example.test/repo.git"), "branch":"main"}}));
    lab.fails("$.spec.sources.self.url");
    fs::write(lab.source.join(YAML), format!("{SECRET}: [")).unwrap();
    lab.fails("$");
    assert!(!lab.target.exists());
}

#[test]
fn docker_ports_remain_guest_local_and_bind_sources_are_checked() {
    let lab = Lab::new();
    let docker = |s: &mut Value| {
        s["networks"]["bridge"] =
            json!({"cidr":"172.23.0.0/16","mode":"shared","backend":"docker","natEgress":false});
        s["vms"]["web"]["roles"] = json!(["router", "docker"]);
        s["vms"]["web"]["networks"]
            .as_array_mut()
            .unwrap()
            .push(json!({"name":"bridge","ip":"172.23.0.2"}));
        s["vms"]["web"]["containers"]["app"] = json!({"image":"example:1", "ports":["8080:80", "10.80.2.10:8081:81/tcp", "127.0.0.1:8082:82"],"volumes":["./data:/data"]});
    };
    fs::create_dir_all(lab.source.join("data")).unwrap();
    fs::create_dir_all(lab.target.join("data")).unwrap();
    for field in ["env", "command", "build", "image", "ports"] {
        lab.set(|s| {
            docker(s);
            let app = &mut s["vms"]["web"]["containers"]["app"];
            match field {
                "env" => app[field] = json!({"PASSWORD": SECRET}),
                "command" => app[field] = json!(["--password", SECRET]),
                "image" => app[field] = json!(format!("git:{SECRET}@example.test:5000/app:latest")),
                "ports" => app[field] = json!(["10.80.0.2:8081:81/tcp"]),
                _ => {
                    app.as_object_mut().unwrap().remove("image");
                    app["build"] = json!({"context":".","args":{"KEY":SECRET}});
                    fs::write(lab.source.join("Dockerfile"), "FROM scratch").unwrap();
                }
            }
        });
        let result = lab.run(&[], 3);
        assert!(result["errors"][0]["path"]
            .as_str()
            .unwrap()
            .starts_with("$.spec.vms.web.containers.app."));
        assert!(!lab.target.join(YAML).exists());
    }
    lab.set(docker);
    lab.run(&[], 0);
    let doc = lab.verify();
    let web = &doc["spec"]["vms"]["web"];
    assert_eq!(web["containers"]["app"]["ports"][0], "8080:80");
    assert_eq!(
        web["containers"]["app"]["ports"][1],
        format!("{}:8081:81/tcp", web["networks"][0]["ip"].as_str().unwrap())
    );
    assert_eq!(web["containers"]["app"]["ports"][2], "127.0.0.1:8082:82");
    assert!(web["networks"][1]["ip"].as_str().unwrap().ends_with(".2"));
    assert_ne!(web["networks"][1]["ip"], "172.23.0.2");
}

#[test]
fn reserved_project_names_local_state_and_storage_choices_block_reuse() {
    let lab = Lab::new();
    for name in ["default", "lab", "Bad.Name", "../escape"] {
        let out = lab
            .command()
            .args([
                "stack", "fork", "--name", name, "-C", "lab", "--output", "feature", "--format",
                "json",
            ])
            .output()
            .unwrap();
        assert_eq!(envelope(out, 3)["errors"][0]["path"], "$.spec.project");
    }
    fs::create_dir_all(lab.state.join("config")).unwrap();
    let settings = lab.state.join("config/storage.json");
    fs::write(&settings, r#"{"stacks":{"feature-x":"disk-uuid"}}"#).unwrap();
    lab.fails("$.spec.project");
    fs::write(&settings, r#"{"default":"missing-disk"}"#).unwrap();
    lab.fails("$.spec.project");
    fs::write(&settings, "{}").unwrap();
    fs::create_dir_all(lab.state.join("vms/feature-x/web")).unwrap();
    fs::write(lab.state.join("vms/feature-x/web/vm.json"), SECRET).unwrap();
    lab.fails("$.spec.project");
    assert!(!lab.target.exists());
}

#[test]
fn usage_errors_are_json_and_force_is_never_an_option() {
    let lab = Lab::new();
    for args in [
        vec![],
        vec!["--name", "x"],
        vec!["--name", "x", "--output", "--dry-run"],
        vec!["--volume", "bad"],
        vec!["--force"],
    ] {
        let out = lab
            .command()
            .args(["stack", "fork", "--format", "json"])
            .args(args)
            .output()
            .unwrap();
        envelope(out, 2);
    }
    assert!(!lab.target.exists());
}

#[test]
fn sibling_forks_never_publish_the_same_allocations_even_if_started_together() {
    let lab = Lab::new();
    let command = |name: &str| {
        let mut cmd = lab.command();
        cmd.args([
            "stack", "fork", "--name", name, "-C", "lab", "--output", name, "--format", "json",
        ]);
        cmd
    };
    let children = ["alpha", "beta"].map(|project| {
        (
            project,
            command(project)
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .unwrap(),
        )
    });
    let mut plans = vec![];
    for (name, child) in children {
        let output = child.wait_with_output().unwrap();
        if output.status.success() {
            plans.push(envelope(output, 0));
        } else {
            envelope(output, 3);
            assert!(!lab.source.with_file_name(name).exists());
        }
    }
    assert!(!plans.is_empty());
    for name in ["alpha", "beta"] {
        if !lab.source.with_file_name(name).exists() {
            plans.push(envelope(command(name).output().unwrap(), 0));
        }
    }
    for path in [
        "$.spec.networks.lan.cidr",
        "$.spec.networks.dmz.cidr",
        "$.spec.ports[0]",
        "$.spec.vms.web.ports[0]",
        "$.spec.ingress.httpsPort",
        "$.spec.oidc.listen",
    ] {
        assert_ne!(
            proposed(&plans[0], path),
            proposed(&plans[1], path),
            "{path}"
        );
    }
}

#[test]
fn remapping_to_another_stacks_volume_is_refused_even_via_symlink() {
    let lab = Lab::new();
    let neighbor = lab.source.with_file_name("neighbor");
    fs::create_dir_all(neighbor.join("files")).unwrap();
    fs::write(neighbor.join(YAML), EXAMPLE.replace("lab", "other")).unwrap();
    fs::create_dir_all(lab.source.join("files")).unwrap();
    fs::create_dir_all(&lab.target).unwrap();
    fs::create_dir_all(lab.state.join("config")).unwrap();
    fs::write(
        lab.state.join("config/volume-allowlist"),
        neighbor.to_str().unwrap(),
    )
    .unwrap();
    symlink(neighbor.join("files"), lab.target.join("mounted")).unwrap();
    lab.set(|s| {
        s["volumes"] = json!({"app":"./files"});
        s["vms"]["web"]["mounts"] = json!([{"source":"app","target":"/data"}]);
    });
    let result = lab.run(&["--volume", "app=mounted"], 3);
    assert_eq!(result["errors"][0]["path"], "$.spec.volumes.app");
    assert!(result["errors"][0]["message"]
        .as_str()
        .unwrap()
        .contains("shared writable"));
    assert!(!lab.target.join(YAML).exists());
}

#[test]
fn claims_oidc_aliases_and_cluster_ranges_are_translated_together() {
    let lab = Lab::new();
    lab.set(|s| {
        s["serviceClaims"] = json!({
            "extra":{"kind":"ingress","host":"extra.svc.lab.vz.test","backend":{"vm":"web","port":4242}},
            "client":{"kind":"oidc","clientID":"client","redirectURIs":["https://extra.svc.lab.vz.test/callback"]}
        });
        s["kubernetes"]["clusters"]["test"] = json!({
            "version":"v1.32.0+k3s1","sha256":"a".repeat(64),"server":"web","network":"dmz",
            "podCIDR":"10.42.0.0/16","serviceCIDR":"10.43.0.0/16"
        });
        s["observability"]["probes"][0]["target"] = json!("https://web.localhost/ready");
        s["observability"]["probes"][3]["target"] = json!("10.80.0.253:443");
        s["vms"]["web"]["ports"] = json!(["2222:22","127.0.0.1:2345:router:2346"]);
        s["ports"] = json!(["127.0.0.1:8080:web:80"]);
    });
    let plan = lab.run(&[], 0);
    let doc = lab.verify();
    let spec = &doc["spec"];
    let https = proposed(&plan, "$.spec.ingress.httpsPort");
    assert_eq!(
        spec["serviceClaims"]["extra"]["host"],
        "extra.svc.feature-x.vz.test"
    );
    assert_eq!(
        spec["serviceClaims"]["client"]["redirectURIs"][0],
        format!("https://extra.svc.feature-x.vz.test:{https}/callback")
    );
    assert_eq!(
        spec["observability"]["probes"][0]["target"],
        format!("https://web.svc.feature-x.vz.test:{https}/ready")
    );
    let cluster = &spec["kubernetes"]["clusters"]["test"];
    let lan: Ipv4Net = proposed(&plan, "$.spec.networks.lan.cidr").parse().unwrap();
    assert_eq!(
        spec["observability"]["probes"][3]["target"],
        format!(
            "{}:{https}",
            std::net::Ipv4Addr::from(u32::from(lan.broadcast()) - 2)
        )
    );
    assert_ne!(cluster["podCIDR"], "10.42.0.0/16");
    assert_ne!(cluster["serviceCIDR"], "10.43.0.0/16");
    assert_ne!(cluster["serviceCIDR"], cluster["podCIDR"]);
    assert_eq!(
        spec["ports"][0],
        format!("127.0.0.1:{}:web:80", proposed(&plan, "$.spec.ports[0]"))
    );
    assert_eq!(
        spec["vms"]["web"]["ports"][1],
        format!(
            "127.0.0.1:{}:router:2346",
            proposed(&plan, "$.spec.vms.web.ports[1]")
        )
    );
}

#[test]
fn stack_help_documents_the_three_steps() {
    let lab = Lab::new();
    let help = lab
        .command()
        .args(["stack", "fork", "--help"])
        .output()
        .unwrap();
    assert!(help.status.success());
    let help = String::from_utf8(help.stdout).unwrap();
    let command = "vzctl stack fork -C ./lab --name feature-x --output ../feature-x";
    assert!(help.contains(&format!("{command} --dry-run")));
    assert!(help.contains(&format!("{command}\n")));
    assert!(help.contains("vzctl validate -C ../feature-x"));
    assert!(!lab.target.exists());
}

#[test]
fn a_custom_source_file_does_not_hide_the_regular_stack_in_the_same_directory() {
    let lab = Lab::new();
    fs::write(lab.source.join("template.yaml"), EXAMPLE).unwrap();
    let command = || {
        lab.command()
            .args([
                "stack",
                "fork",
                "--config",
                "lab/template.yaml",
                "--name",
                "feature-x",
                "--output",
                "feature",
                "--dry-run",
                "--format",
                "json",
            ])
            .output()
            .unwrap()
    };
    fs::write(lab.source.join(YAML), EXAMPLE.replace("lab", "feature-x")).unwrap();
    assert_eq!(
        envelope(command(), 3)["errors"][0]["path"],
        "$.spec.project"
    );
    fs::write(
        lab.source.join(YAML),
        EXAMPLE.replace("lab", "another").replace("8080:", "8081:"),
    )
    .unwrap();
    let plan = envelope(command(), 0);
    assert_ne!(proposed(&plan, "$.spec.ports[0]"), "8081");
    assert!(!lab.target.exists());
}

#[test]
fn project_credentials_stay_in_host_state_and_are_requested_for_the_new_project() {
    let lab = Lab::new();
    lab.set(|s| s["oidc"] = json!({
        "issuer":"https://auth.svc.lab.vz.test",
        "uplink":{"type":"oidc","issuer":"https://idp.example.test","clientID":"dev","clientSecretFile":"client-secret"}
    }));
    let oidc = lab.state.join("projects/lab/oidc");
    fs::create_dir_all(&oidc).unwrap();
    fs::write(oidc.join("client-secret"), SECRET).unwrap();
    let plan = lab.run(&[], 0);
    assert!(plan["notes"]
        .to_string()
        .contains("$.spec.oidc.uplink.clientSecretFile"));
    assert_eq!(
        lab.verify()["spec"]["oidc"]["uplink"]["clientSecretFile"],
        "client-secret"
    );
    assert!(!lab.target.join("client-secret").exists());
    assert!(!lab.state.join("projects/feature-x").exists());
    assert_eq!(
        fs::read_to_string(oidc.join("client-secret")).unwrap(),
        SECRET
    );
}
