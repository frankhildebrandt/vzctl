//! End-to-end snapshots with a private supervisor socket, fake SSH and serial
//! logs. Neither host Docker nor key setup may run, even on a failed read.
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::process::{Command, Output};
use std::thread;
use std::time::{Duration, Instant};

const STACK: &str = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: from-yaml }
spec:
  project: lab
  domain: lab.vz.test
  dns: { enabled: true, hostResolver: true, hostListen: "127.0.0.1:15353", forward: { enabled: true, upstream: system } }
  images: { base: { from: ubuntu-latest, role: base, tag: v1 } }
  networks:
    lan: { cidr: 10.90.0.0/24, mode: shared }
    bridge: { cidr: 10.91.0.0/24, mode: shared, backend: docker, natEgress: false }
  routes: []
  policies: []
  vms:
    app:
      from: base
      disk: 4G
      networks: [{ name: lan, ip: 10.90.0.10 }, { name: bridge, ip: 10.91.0.2 }]
      logs: { journald: [web.service] }
      roles: [docker, router]
"#;

const TWO_VMS: &str = r#"
      containers:
        cache: { image: redis }
      composeFiles: [compose.yaml]
    db:
      from: base
      disk: 4G
      networks: [{ name: lan, ip: 10.90.0.11 }]
      logs: { journald: [web.service] }
"#;

struct Lab(tempfile::TempDir);

impl Lab {
    fn new(extra: &str) -> Self {
        let lab = Self(
            tempfile::Builder::new()
                .prefix("vz logs ")
                .tempdir_in("/tmp")
                .unwrap(),
        );
        let root = lab.0.path();
        fs::write(
            root.join("hypernetwork.config.yaml"),
            format!("{STACK}{extra}"),
        )
        .unwrap();
        fs::write(
            root.join("compose.yaml"),
            "services: { worker: {image: busybox} }",
        )
        .unwrap();
        for key in ["app", "db", "other"] {
            let path = root.join("vms/lab").join(key);
            fs::create_dir_all(&path).unwrap();
            fs::write(
                path.join("vm.json"),
                json!({"vm_id":format!("lab/{key}"),"roles":["docker"]}).to_string(),
            )
            .unwrap();
        }
        for (file, contents) in [
            ("projects/lab/docker/id_ed25519", "PRIVATE fixture key"),
            ("projects/lab/docker/id_ed25519.pub", "fixture public key"),
            (
                "projects/lab/docker/known_hosts",
                "10.90.0.10 fixture\n10.90.0.33 other\n",
            ),
            (
                "projects/lab/docker/ssh_config",
                "Host docker.svc.lab.vz.test\n  HostName 10.90.0.33\n",
            ),
            (".ssh/config", "Host *\n  HostName 10.90.0.33\n"),
            (".ssh/known_hosts", "previous guest keys"),
            (".docker/config.json", r#"{"currentContext":"foreign"}"#),
            (
                ".docker/contexts/meta/other/meta.json",
                r#"{"Name":"vzctl-lab","Endpoints":{"docker":{"Host":"ssh://vzctl@10.90.0.33"}}}"#,
            ),
        ] {
            let path = root.join(file);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, contents).unwrap();
        }
        for tool in ["docker", "ssh-keygen"] {
            lab.script(tool, r#"echo "$0 $*" >> "$HOME/forbidden"; exit 91"#);
        }
        lab.script(
            "ssh",
            r#"
echo "$*" >> "$HOME/calls"
for remote do :; done
case "$remote" in
  *'docker --host unix:///var/run/docker.sock ps --all --no-trunc --format '*)
    echo '["ab0123456789","cache","true","app",""]'
    echo '["cd0123456789","app-compose-worker-1","","","app-compose"]'
    echo '["dead","wrong","true","db",""]'
    echo '["beef","manual","","",""]'
    echo '["feed","foreign","","","other-compose"]'
    echo '["bad","stale","true","app",""]'
    ;;
  *'docker --host unix:///var/run/docker.sock logs --timestamps --tail '*)
    case "${remote##* }" in
      ab0123456789)
        echo '-----BEGIN PRIVATE KEY-----'
        echo 'PRIVATE'
        echo '-----END PRIVATE KEY-----'
        echo '2026-01-01T10:00:07.000000001Z cache started'
        echo '2026-01-01T10:00:06Z cache stderr' >&2
        echo '2026-01-01T10:00:01Z Authorization: Bearer PRIVATE' ;;
      cd0123456789) echo '2026-01-01T10:00:07.000000002Z worker' ;;
      *) echo PRIVATE; exit 97 ;;
    esac ;;
  *) exit 98 ;;
esac
"#,
        );
        lab
    }

    fn script(&self, name: &str, body: &str) {
        let path = self.0.path().join(name);
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }

    fn protected_files(&self) -> Vec<(std::path::PathBuf, Vec<u8>, u32, std::time::SystemTime)> {
        let mut files = Vec::new();
        for dir in [
            ".ssh",
            ".docker",
            ".docker/contexts/meta/other",
            "projects/lab/docker",
        ] {
            for entry in fs::read_dir(self.0.path().join(dir)).unwrap() {
                let path = entry.unwrap().path();
                let metadata = path.metadata().unwrap();
                if metadata.is_file() {
                    files.push((
                        path.clone(),
                        fs::read(path).unwrap(),
                        metadata.permissions().mode(),
                        metadata.modified().unwrap(),
                    ));
                }
            }
        }
        files.sort();
        files
    }

    fn serial(&self, key: &str, text: &str) {
        let hash = format!("lab/{key}")
            .bytes()
            .fold(0xcbf29ce484222325_u64, |h, b| {
                (h ^ u64::from(b)).wrapping_mul(0x100000001b3)
            });
        fs::write(
            self.0.path().join(format!("lab_{key}-{hash:x}.serial.log")),
            text,
        )
        .unwrap();
    }

    fn command(&self) -> Command {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_vzctl"));
        let root = self.0.path();
        cmd.env_clear()
            .env("VZCTL_STATE_DIR", root)
            .env("VZCTL_LOGS_DIR", root)
            .env("HOME", root)
            .env("PATH", root)
            .env("DOCKER_CONTEXT", "default")
            .env("DOCKER_HOST", "unix:///var/run/docker.sock")
            .env("DOCKER_SSH_COMMAND", "forbidden")
            .args(["stack", "logs"]);
        cmd
    }

    /// Keep a deliberately slow connection open, but continue serving all
    /// other queries. An empty connection after CLI exit stops the listener.
    fn run(&self, args: &[&str], respond: impl Fn(&Value) -> Option<Value> + Send) -> Output {
        let before = self.protected_files();
        let socket = self.0.path().join("vz.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let result = thread::scope(|scope| {
            scope.spawn(move || {
                let mut held = Vec::new();
                for stream in listener.incoming() {
                    let mut stream = stream.unwrap();
                    let mut line = String::new();
                    if BufReader::new(&stream).read_line(&mut line).unwrap() == 0 {
                        break;
                    }
                    let request: Value = serde_json::from_str(&line).unwrap();
                    let Some(mut response) = respond(&request) else {
                        held.push(stream);
                        continue;
                    };
                    response["id"] = request["id"].clone();
                    response["jsonrpc"] = json!("2.0");
                    writeln!(stream, "{response}").unwrap();
                }
            });
            let output = self
                .command()
                .arg("-C")
                .arg(self.0.path())
                .args(args)
                .output()
                .unwrap();
            drop(UnixStream::connect(&socket).unwrap());
            output
        });
        fs::remove_file(socket).unwrap();
        assert_eq!(
            self.protected_files(),
            before,
            "SSH/Docker configuration changed"
        );
        assert!(!self.0.path().join("forbidden").exists());
        assert!(!self.0.path().join("projects/default").exists());
        for stream in [&result.stdout, &result.stderr] {
            assert!(
                !String::from_utf8_lossy(stream).contains("PRIVATE"),
                "{result:?}"
            );
        }
        result
    }
}

fn envelope(output: &Output, code: i32) -> Value {
    assert_eq!(output.status.code(), Some(code), "{output:?}");
    let value: Value = serde_json::from_slice(&output.stdout).expect("one JSON document");
    assert_eq!(value["apiVersion"], "vzctl.dev/v1");
    assert_eq!(value["command"], "stack.logs");
    assert_eq!(value["exit_code"], code);
    value
}

fn ok(result: Value) -> Option<Value> {
    Some(json!({"result":result}))
}

fn guest(body: Value) -> Option<Value> {
    ok(json!({"status":200, "body_b64": STANDARD.encode(body.to_string())}))
}

fn active(request: &Value) -> Option<Value> {
    let params = &request["params"];
    match request["method"].as_str().unwrap() {
        "vm.list" => ok(json!([
            {"vm_id":"other/app","state":"running"},
            {"vm_id":"lab/other","state":"running"},
            {"vm_id":"default/docker","state":"stopped"},
            {"vm_id":"lab/db","state":"running"},
            {"vm_id":"lab/app","state":"running"}
        ])),
        "net.list" => ok(json!({
            "networks":[{"id":"lab/lan","name":"lan","cidr":"10.90.0.0/24","backend":"vmnet",
                         "project":"lab","gateway":"10.90.0.254","dns":"10.90.0.254"}],
            "attachments":[
                {"vm_id":"lab/other","network_id":"lab/lan","network":"lan","ip":"10.90.0.33","project":"lab"},
                {"vm_id":"lab/app","network_id":"lab/lan","network":"lan","ip":"10.90.0.10","project":"lab"}
            ]
        })),
        "vm.agent.services.list" => {
            assert!(matches!(
                params["vm_id"].as_str(),
                Some("lab/app" | "lab/db")
            ));
            ok(
                json!({"services":[{"name":"watch","kind":"iwatch","url":"PRIVATE"},
                                    {"name":"ignored","kind":"unknown"},{"name":"watch"}]}),
            )
        }
        "vm.agent.services.http" => {
            assert_eq!(params["method"], "GET");
            let id = params["vm_id"].as_str().unwrap();
            assert!(matches!(id, "lab/app" | "lab/db"));
            match params["name"].as_str().unwrap() {
                "web.service" => {
                    assert!(params["path"]
                        .as_str()
                        .unwrap()
                        .starts_with("/api/logs?tail="));
                    guest(json!({"lines":[
                        {"ts":"2026-01-01T10:00:02Z","text":"password=PRIVATE","fields":{"KEY":"PRIVATE"}},
                        {"ts":"2026-01-01T10:00:04Z","text":format!("journal {id}")},
                    ]}))
                }
                "watch" => {
                    assert!(params["path"]
                        .as_str()
                        .unwrap()
                        .starts_with("/api/logs?limit="));
                    guest(json!({"items":[
                        {"ts":"2026-01-01T11:00:04+01:00","text":format!("first {id}")},
                        {"ts":"2026-01-01T10:00:04.000Z","text":format!("second {id}")},
                    ]}))
                }
                other => panic!("unexpected source: {other}"),
            }
        }
        other => panic!("unexpected RPC: {other}"),
    }
}

#[test]
fn shared_tail_is_chronological_stable_and_scoped_to_stack_owners() {
    let lab = Lab::new(TWO_VMS);
    lab.serial("app", "no timestamp\n2026-01-01T10:00:03Z old\n");
    lab.serial("db", "[2026-01-01T10:00:05Z] boot\n");
    lab.serial("other", "2026-01-01T10:00:11Z PRIVATE\n");
    let args = ["--tail", "9", "--format", "json"];
    let result = envelope(&lab.run(&args, active), 0);
    assert_eq!(result, envelope(&lab.run(&args, active), 0));
    assert_eq!(result["status"], "ok", "{result}");
    assert_eq!(result["stack"], json!({"project":"lab","name":"from-yaml"}));
    assert_eq!(result["summary"]["lines"], 9);
    let lines = result["lines"].as_array().unwrap();
    assert_eq!(
        lines
            .iter()
            .map(|line| line["text"].as_str().unwrap())
            .collect::<Vec<_>>(),
        [
            "second lab/app",
            "journal lab/app",
            "first lab/db",
            "second lab/db",
            "journal lab/db",
            "boot",
            "cache stderr",
            "cache started",
            "worker",
        ]
    );
    assert_eq!(lines[0]["service"], "watch");
    assert_eq!(lines[1]["service"], "web.service");
    assert_eq!(lines[1]["vm_id"], "lab/app");
    assert_eq!(lines[2]["timestamp"], "2026-01-01T11:00:04+01:00");
    assert_eq!(lines[4]["service"], "web.service");
    assert_eq!(lines[4]["vm_id"], "lab/db");
    assert_eq!(lines[5]["source"], "serial");
    assert_eq!(lines[6]["container"], "cache");
    assert_eq!(lines[7]["vm_id"], "lab/app");
    assert_eq!(lines[8]["container"], "app-compose-worker-1");
    let calls = fs::read_to_string(lab.0.path().join("calls")).unwrap();
    assert_eq!(
        calls.matches("logs --timestamps --tail 9").count(),
        4,
        "{calls}"
    );
    assert!(!calls.contains("default"));
    let project = lab.0.path().join("projects/lab/docker");
    for read in calls.lines() {
        for flag in [
            "-F none",
            "-oStrictHostKeyChecking=yes",
            "-oUpdateHostKeys=no",
            "-oIdentitiesOnly=yes",
            "-oIdentityAgent=none",
            "-oControlPath=none",
            "-oBatchMode=yes",
        ] {
            assert!(read.contains(flag), "{read}");
        }
        for option in ["UserKnownHostsFile", "GlobalKnownHostsFile"] {
            assert!(
                read.contains(&format!(
                    r#"-o{option}="{}/known_hosts""#,
                    project.display()
                )),
                "{read}"
            );
        }
        assert!(
            read.contains(&format!(
                r#"-oIdentityFile="{}/id_ed25519" vzctl@10.90.0.10 exec "#,
                project.display()
            )),
            "{read}"
        );
        assert!(!read.contains("10.90.0.33"));
    }
    let human = lab.run(&[], active);
    assert!(human.status.success(), "{human:?}");
    let stdout = String::from_utf8(human.stdout).unwrap();
    assert!(
        stdout.contains("lab/db journald/web.service journal lab/db"),
        "{stdout}"
    );
    assert_eq!(
        stdout.matches("lab/app container/cache [redacted]").count(),
        4
    );
    assert!(stdout.contains("[no time] lab/app serial no timestamp"));
}

#[test]
fn timeout_and_http_failure_leave_other_sources_intact() {
    let lab = Lab::new("");
    let started = Instant::now();
    let result = envelope(
        &lab.run(&["--format", "json"], |request| {
            match request["method"].as_str().unwrap() {
                "vm.agent.services.list" => {
                    ok(json!({"services":[{"name":"bad"},{"name":"good"}]}))
                }
                "vm.agent.services.http" => match request["params"]["name"].as_str().unwrap() {
                    "web.service" => None,
                    "bad" => ok(json!({"status":503, "body_b64":STANDARD.encode("PRIVATE")})),
                    "good" => guest(json!({"lines":[{"text":"still here"}]})),
                    name => panic!("unexpected source: {name}"),
                },
                _ => active(request),
            }
        }),
        0,
    );
    assert!(started.elapsed() < Duration::from_secs(8));
    assert_eq!(result["status"], "warn");
    assert_eq!(result["summary"]["failed_sources"], 3);
    assert_eq!(result["sources"][0]["source"], "serial");
    assert_eq!(result["sources"][1]["reason"], "timeout");
    assert_eq!(result["sources"][2]["reason"], "HTTP 503");
    assert_eq!(result["lines"][0]["text"], "still here");
}

#[test]
fn stopped_vms_allow_only_local_serial_history_and_never_start_docker() {
    let lab = Lab::new(TWO_VMS);
    let stopped = |request: &Value| {
        assert_eq!(request["method"], "vm.list");
        // db is absent, as after a normal stop.
        ok(
            json!([{"vm_id":"lab/app","state":"stopped"},{"vm_id":"default/docker","state":"stopped"}]),
        )
    };
    let args = ["--format", "json"];
    let result = envelope(&lab.run(&args, stopped), 0);
    assert_eq!(result["status"], "ok");
    assert_eq!(result["lines"], json!([]));
    assert!(result["sources"]
        .as_array()
        .unwrap()
        .iter()
        .all(|source| source["status"] == "skipped" && source["reason"] == "vm_stopped"));
    lab.serial("app", "last shutdown\n");
    let history = envelope(&lab.run(&args, stopped), 0);
    assert_eq!(history["lines"][0]["text"], "last shutdown");
    assert!(!lab.0.path().join("calls").exists());
}

#[test]
fn no_successful_reader_is_different_from_a_successful_empty_read() {
    let lab = Lab::new("");
    let args = ["--format", "json"];
    let failed = envelope(
        &lab.run(&args, |request| match request["method"].as_str().unwrap() {
            "vm.agent.services.http" => {
                ok(json!({"status":404, "body_b64":STANDARD.encode("PRIVATE")}))
            }
            "vm.agent.services.list" => ok(json!({"services":[]})),
            _ => active(request),
        }),
        26,
    );
    assert_eq!(failed["status"], "fail");
    assert_eq!(failed["lines"], json!([]));
    assert_eq!(failed["summary"]["failed_sources"], 2);
    assert_eq!(failed["sources"][1]["reason"], "HTTP 404");

    lab.serial("app", "");
    let empty = envelope(
        &lab.run(&args, |request| match request["method"].as_str().unwrap() {
            "vm.agent.services.http" => guest(json!({"lines":[]})),
            "vm.agent.services.list" => ok(json!({"services":[]})),
            _ => active(request),
        }),
        0,
    );
    assert_eq!(empty["status"], "ok");
    assert_eq!(empty["lines"], json!([]));
    assert_eq!(empty["summary"]["failed_sources"], 0);
}

#[test]
fn missing_ambiguous_and_unknown_state_never_imply_a_clean_stop() {
    let lab = Lab::new("");
    lab.serial("app", "local history");
    for response in [
        json!({"error":{"code":-32000,"message":"PRIVATE"}}),
        json!({"result":[{"vm_id":"lab/app","state":"stopped"},{"vm_id":"lab/app","state":"running"}]}),
        json!({"result":[{"vm_id":"lab/app","state":"failed"}]}),
        json!({"result":[{"vm_id":"lab/app","state":"unknown"}]}),
    ] {
        let result = envelope(
            &lab.run(&["--format", "json"], |request| {
                assert_eq!(request["method"], "vm.list");
                Some(response.clone())
            }),
            0,
        );
        assert_eq!(result["status"], "warn", "{result}");
        assert_eq!(result["lines"][0]["text"], "local history");
        assert_eq!(result["sources"][1]["status"], "fail");
    }
}

#[test]
fn flags_clock_anomalies_keeps_original_times_and_filters_before_output() {
    let lab = Lab::new("");
    lab.serial(
        "app",
        "without a date\nroot_password=PRIVATE\nchpasswd PRIVATE\n\
        -----BEGIN PRIVATE KEY-----\nPRIVATE\n-----END PRIVATE KEY-----\n",
    );
    let snapshot = |request: &Value| match request["method"].as_str().unwrap() {
        "vm.agent.services.list" => ok(json!({"services":[{"name":"watch"}]})),
        "vm.agent.services.http" if request["params"]["name"] == "web.service" => {
            guest(json!({"lines":[
                {"ts":"2026-01-01T10:00:00Z","text":"old"},
                {"ts":"2026-01-01T09:00:00Z","text":"went back"},
                {"ts":"9999-12-31T23:59:59Z","text":"future","fields":{"token":"PRIVATE"}}
            ]}))
        }
        "vm.agent.services.http" => guest(json!({"lines":[
            {"text":"token=PRIVATE"},
            {"ts":"not-a-time","text":"unparseable"},
            {"ts":"2026-01-01T09:50:00Z","text":"https://user:PRIVATE@example.test"},
            {"text":"\u{1b}unexpected\nsecond line"},
            {"text":format!("PRIVATE{}password", "x".repeat(4096))}
        ]})),
        _ => active(request),
    };
    let result = envelope(&lab.run(&["--format", "json"], snapshot), 0);
    assert_eq!(result["summary"]["tail"], 200);
    assert_eq!(result["summary"]["redacted"], 8);
    let find = |text: &str| {
        result["lines"]
            .as_array()
            .unwrap()
            .iter()
            .find(|line| line["text"] == text)
            .unwrap()
    };
    assert_eq!(find("without a date")["timestamp"], Value::Null);
    assert_eq!(find("without a date")["time_status"], "missing");
    assert_eq!(find("unparseable")["time_status"], "invalid");
    assert_eq!(find("future")["time_status"], "clock_skew");
    assert_eq!(find("went back")["time_status"], "clock_skew");
    assert_eq!(find("went back")["timestamp"], "2026-01-01T09:00:00Z");
    assert_eq!(find("old")["time_status"], "ok");
    assert_eq!(find("unexpectedsecond line")["service"], "watch");
    let human = String::from_utf8(lab.run(&[], snapshot).stdout).unwrap();
    assert!(human.contains("9999-12-31T23:59:59Z [clock skew] lab/app journald/web.service future"));
    assert!(human.contains("[invalid time] lab/app iwatch/watch unparseable"));
}

#[test]
fn oversized_serial_prefix_and_overlong_guest_array_are_bounded() {
    let lab = Lab::new("");
    lab.serial(
        "app",
        &format!("password={}PRIVATE\nrecent", "x".repeat(1024 * 1024)),
    );
    let output = lab.run(&["--format", "json", "--tail", "2"], |request| match request["method"].as_str().unwrap() {
        "vm.agent.services.list" => Some(json!({"error":{"code":-32018,"message":"PRIVATE"}})),
        "vm.agent.services.http" => {
            assert_eq!(request["params"]["path"], "/api/logs?tail=2");
            guest(json!({"lines":["PRIVATE","2026-01-01T12:00:00Z before","2026-01-01T12:00:01Z now"]}))
        }
        _ => active(request),
    });
    let result = envelope(&output, 0);
    assert_eq!(result["status"], "warn");
    assert_eq!(result["sources"][0]["lines"], 1);
    assert_eq!(result["sources"][0]["truncated"], true);
    assert_eq!(result["sources"][1]["lines"], 2);
    assert_eq!(result["sources"][1]["truncated"], true);
    assert_eq!(result["lines"][0]["text"], "before");
    assert_eq!(result["lines"][1]["text"], "now");
    assert_eq!(result["sources"][2]["status"], "fail");
}

#[test]
fn help_and_early_errors_do_not_contact_the_supervisor() {
    let lab = Lab::new("");
    let help = lab.command().arg("--help").output().unwrap();
    assert!(help.status.success());
    let text = String::from_utf8(help.stdout).unwrap();
    assert!(text.contains("vzctl stack logs"));
    assert!(text.contains("--tail N"));
    assert!(text.contains("--no-start"));
    for args in [
        vec!["--tail", "0"],
        vec!["--tail", "1001"],
        vec!["--tail", "-1"],
        vec!["--tail", "abc"],
        vec!["--follow"],
        vec!["--tail"],
        vec!["-C"],
    ] {
        let output = lab
            .command()
            .args(args)
            .args(["--format", "json"])
            .output()
            .unwrap();
        assert_eq!(envelope(&output, 2)["status"], "fail");
    }
    let output = lab
        .command()
        .arg("-C")
        .arg(lab.0.path().join("missing"))
        .args(["--format", "json"])
        .output()
        .unwrap();
    assert_eq!(envelope(&output, 3)["status"], "fail");
}

#[test]
fn broken_service_entries_and_truncated_bodies_do_not_hide_valid_services() {
    let lab = Lab::new("");
    lab.serial("app", "");
    let result = envelope(&lab.run(&["--format","json"], |request| match request["method"].as_str().unwrap() {
        "vm.agent.services.list" => ok(json!({"services":[{"name":"bad/PRIVATE"},{"name":"cut"},{"name":"watch"}]})),
        "vm.agent.services.http" => match request["params"]["name"].as_str().unwrap() {
            "web.service" => ok(json!({"status":200,"name":"different","body_b64":STANDARD.encode("PRIVATE")})),
            "cut" => ok(json!({"status":200,"truncated":true,"body_b64":STANDARD.encode("PRIVATE")})),
            "watch" => guest(json!(["valid"])),
            _ => panic!("invalid service queried"),
        },
        _ => active(request),
    }), 0);
    assert_eq!(result["status"], "warn");
    assert_eq!(result["summary"]["failed_sources"], 3);
    assert_eq!(result["lines"][0]["text"], "valid");
    assert_eq!(result["sources"][1]["reason"], "guest source mismatch");
    assert_eq!(result["sources"][2]["reason"], "guest response truncated");
}

#[test]
fn foreign_container_with_declared_name_is_skipped_and_docker_failure_is_local() {
    let lab = Lab::new(TWO_VMS);
    lab.serial("app", "");
    lab.serial("db", "");
    lab.script(
        "ssh",
        r#"
case "$*" in
  *'docker --host unix:///var/run/docker.sock ps '*)
    echo '["ab0123456789","cache","true","db",""]'
    echo '["cd0123456789","worker","","","app-compose"]' ;;
  *'docker --host unix:///var/run/docker.sock logs --timestamps --tail 200 cd0123456789')
    echo PRIVATE >&2; exit 7 ;;
  *) echo unexpected > "$HOME/unexpected"; exit 99 ;;
esac
"#,
    );
    let result = envelope(&lab.run(&["--format", "json"], active), 0);
    assert_eq!(result["status"], "warn", "{result}");
    assert_eq!(result["summary"]["failed_sources"], 2);
    assert!(!lab.0.path().join("unexpected").exists());
    let sources = result["sources"].as_array().unwrap();
    assert!(sources
        .iter()
        .any(|s| s["container"] == "cache" && s["reason"] == "managed container not found"));
    assert!(sources
        .iter()
        .any(|s| s["container"] == "worker" && s["status"] == "fail"));
    assert!(result["lines"]
        .as_array()
        .unwrap()
        .iter()
        .any(|l| l["vm_id"] == "lab/db"));
}

fn docker_failure_only(result: &Value) -> &str {
    assert_eq!(result["status"], "warn", "{result}");
    assert_eq!(result["summary"]["failed_sources"], 1);
    let failure = result["sources"]
        .as_array()
        .unwrap()
        .iter()
        .find(|source| source["status"] == "fail")
        .unwrap();
    assert_eq!(failure["source"], "docker");
    assert_eq!(failure["vm_id"], "lab/app");
    assert!(result["lines"]
        .as_array()
        .unwrap()
        .iter()
        .any(|line| line["vm_id"] == "lab/db" && line["service"] == "web.service"));
    failure["reason"].as_str().unwrap()
}

#[test]
fn missing_ssh_prerequisites_are_not_created_and_only_fail_docker() {
    for (file, reason) in [
        ("id_ed25519", "Docker project SSH key unavailable"),
        ("known_hosts", "Docker project known_hosts unavailable"),
    ] {
        let lab = Lab::new(TWO_VMS);
        lab.serial("app", "");
        lab.serial("db", "");
        let missing = lab.0.path().join("projects/lab/docker").join(file);
        fs::remove_file(&missing).unwrap();
        let result = envelope(&lab.run(&["--format", "json"], active), 0);
        assert_eq!(docker_failure_only(&result), reason);
        assert!(!missing.exists());
        assert!(!lab.0.path().join("calls").exists());
    }
}

#[test]
fn rejected_ssh_host_key_is_not_replaced_or_retried() {
    let lab = Lab::new(TWO_VMS);
    lab.serial("app", "");
    lab.serial("db", "");
    lab.script(
        "ssh",
        r#"
echo "$*" >> "$HOME/calls"
echo 'Host key verification failed. PRIVATE' >&2
exit 255
"#,
    );
    let result = envelope(&lab.run(&["--format", "json"], active), 0);
    assert_eq!(docker_failure_only(&result), "Docker SSH connection failed");
    let calls = fs::read_to_string(lab.0.path().join("calls")).unwrap();
    assert_eq!(calls.lines().count(), 1);
    assert!(calls.contains("-oStrictHostKeyChecking=yes"));
    assert!(calls.contains("vzctl@10.90.0.10"));
}

#[test]
fn a_vm_stopped_between_inventory_and_read_has_no_fallback() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let lab = Lab::new(TWO_VMS);
    lab.serial("app", "");
    lab.serial("db", "");
    let inventories = AtomicUsize::new(0);
    let result = envelope(
        &lab.run(&["--format", "json"], |request| {
            if request["method"] == "vm.list" && inventories.fetch_add(1, Ordering::SeqCst) > 0 {
                return ok(json!([
                    {"vm_id":"lab/other","state":"running"},
                    {"vm_id":"default/docker","state":"running"},
                    {"vm_id":"lab/app","state":"stopped"}
                ]));
            }
            assert_ne!(request["method"], "net.list");
            active(request)
        }),
        0,
    );
    docker_failure_only(&result);
    assert_eq!(inventories.load(Ordering::SeqCst), 2);
    assert!(!lab.0.path().join("calls").exists());
}
