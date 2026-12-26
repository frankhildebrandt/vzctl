//! End-to-end lock checks use only disposable Git repositories, tiny raw
//! fixtures and a recording Unix socket. No real supervisor, images or guests.
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::fs::{symlink, MetadataExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::thread;

const CONFIG: &str = "hypernetwork.config.yaml";
const LOCK: &str = "hypernetwork.lock.json";
const RAW: &[u8] = b"synthetic pull object";
const SEALED: &[u8] = b"sealed v1";
const SECRET: &str = "DO_NOT_PUBLISH_THIS_TOKEN";
const STACK: &str = r#"
apiVersion: hypernetwork/v1
kind: Environment
metadata: { name: lab }
spec:
  project: lab
  domain: lab.vz.test
  dns: { enabled: true, hostResolver: false, hostListen: '127.0.0.1:15353', forward: { enabled: true, upstream: system } }
  images:
    stock: { from: ubuntu-latest, role: base }
    custom: { from: ubuntu-latest, role: base, tag: v1 }
  networks:
    lan: { cidr: 10.80.0.0/24, mode: shared }
  routes: []
  policies: []
  vms:
    web: { from: custom, disk: 4G, networks: [{ name: lan, ip: 10.80.0.10 }] }
"#;

fn digest(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

fn git(dir: &Path, args: &[&str]) -> String {
    let output = Command::new("git")
        .current_dir(dir)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_ALLOW_PROTOCOL", "file")
        .env("GIT_AUTHOR_DATE", "2025-01-02T03:04:05Z")
        .env("GIT_COMMITTER_DATE", "2025-01-02T03:04:05Z")
        .args([
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=fixture@example.invalid",
        ])
        .args(args)
        .output()
        .unwrap();
    assert!(output.status.success(), "git {args:?}: {output:?}");
    String::from_utf8(output.stdout).unwrap().trim().to_owned()
}

fn commit(dir: &Path, name: &str, data: &[u8]) -> String {
    fs::write(dir.join(name), data).unwrap();
    git(dir, &["add", "--", name]);
    git(dir, &["commit", "-qm", "fixture"]);
    git(dir, &["rev-parse", "HEAD"])
}

fn replace_read_only(path: &Path, data: &[u8]) {
    let tmp = path.with_extension("new");
    fs::write(&tmp, data).unwrap();
    fs::set_permissions(&tmp, fs::Permissions::from_mode(0o444)).unwrap();
    fs::rename(tmp, path).unwrap();
}

struct Lab {
    root: tempfile::TempDir,
    project: PathBuf,
    state: PathBuf,
    images: PathBuf,
    checkout: PathBuf,
    commit: String,
}

impl Lab {
    fn new() -> Self {
        let root = tempfile::Builder::new()
            .prefix("vz342-")
            .tempdir_in("/private/tmp")
            .unwrap();
        let project = root.path().join("project");
        let checkout = root.path().join("checkout");
        let state = root.path().join("state");
        let images = root.path().join("library");
        for dir in [&project, &checkout, &state] {
            fs::create_dir(dir).unwrap();
        }
        git(&checkout, &["init", "-q", "-b", "main"]);
        let commit = commit(&checkout, "app", b"v1");
        let lab = Self {
            root,
            project,
            state,
            images,
            checkout,
            commit,
        };
        lab.config(
            json!({"app": {"path": "../checkout", "branch": "main", "hooks": {
                "preApply": [format!("echo {SECRET} > ran-hook")]
            }}}),
        );
        lab.images();
        lab
    }

    fn config(&self, sources: Value) {
        let mut stack: Value = serde_yaml::from_str(STACK).unwrap();
        stack["spec"]["sources"] = sources;
        fs::write(
            self.project.join(CONFIG),
            serde_yaml::to_string(&stack).unwrap(),
        )
        .unwrap();
    }

    fn alias(&self) -> PathBuf {
        self.images.join("aliases/ubuntu-latest.json")
    }

    fn raw(&self) -> PathBuf {
        self.images.join(format!("objects/{}.raw", digest(RAW)))
    }

    fn sealed(&self) -> PathBuf {
        self.images.join("sealed/ubuntu-24.04@v1.raw")
    }

    fn images(&self) {
        for dir in ["aliases", "objects", "sealed"] {
            fs::create_dir_all(self.images.join(dir)).unwrap();
        }
        let sealed = self.sealed();
        replace_read_only(&self.raw(), RAW);
        replace_read_only(&sealed, SEALED);
        // Same per-host marker key as image seal. This path must never be portable data.
        let hash = sealed
            .to_str()
            .unwrap()
            .bytes()
            .fold(0xcbf2_9ce4_8422_2325_u64, |h, b| {
                (h ^ u64::from(b)).wrapping_mul(0x100_0000_01b3)
            });
        let marker = self
            .images
            .join(format!("ubuntu-24.04-v1-{hash:016x}.sealed.json"));
        fs::write(&marker, json!({
            "apiVersion": "vzctl.dev/image-seal/v1", "source_path": sealed, "sealed": true, "format": "raw"
        }).to_string()).unwrap();
        let manifest = json!({
            "apiVersion":"vzctl.dev/image-alias/v1", "canonical_alias":"ubuntu-24.04",
            "source": {"url": format!("https://user:{SECRET}@example.invalid/path?token={SECRET}"),
                "algorithm":"sha512", "digest":"e".repeat(128)},
            "image": {"path": format!("objects/{}.raw",digest(RAW)), "sha256":digest(RAW), "format":"raw"},
            "tags": {
                "other": {"sealed":true, "sealed_image":{"path":"sealed/unrelated.raw"}},
                "v1": {"sealed":true,"sealed_image":{
                    "path":"sealed/ubuntu-24.04@v1.raw","marker":marker,"sha256":digest(SEALED),"format":"raw"
                }}
            }
        });
        fs::write(self.alias(), manifest.to_string()).unwrap();
    }

    fn edit_manifest(&self, change: impl FnOnce(&mut Value)) {
        let mut manifest: Value = serde_json::from_slice(&fs::read(self.alias()).unwrap()).unwrap();
        change(&mut manifest);
        fs::write(self.alias(), manifest.to_string()).unwrap();
    }

    fn command(&self, args: &[&str]) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_vzctl"));
        command
            .current_dir(&self.project)
            .env("HOME", self.root.path())
            .env("VZCTL_STATE_DIR", &self.state)
            .env("VZCTL_IMAGES_DIR", &self.images)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_ALLOW_PROTOCOL", "file")
            .args(args);
        command
    }

    fn cli(&self, args: &[&str]) -> Output {
        self.command(args).output().unwrap()
    }

    fn json(&self, args: &[&str], code: i32) -> Value {
        let output = self.cli(&[args, &["--format", "json"]].concat());
        assert_eq!(output.status.code(), Some(code), "{args:?} {output:?}");
        let value: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(value["apiVersion"], "vzctl.dev/v1");
        assert_eq!(value["exit_code"], code);
        assert_eq!(value["status"], if code == 0 { "ok" } else { "fail" });
        assert!(!value.to_string().contains(SECRET));
        assert!(!String::from_utf8_lossy(&output.stderr).contains(SECRET));
        value
    }

    fn lock(&self) -> Value {
        let result = self.json(&["stack", "lock", "-C", "."], 0);
        assert_eq!(result["command"], "stack.lock");
        result["lock"].clone()
    }

    fn bytes(&self) -> Vec<u8> {
        fs::read(self.project.join(LOCK)).unwrap()
    }

    fn reject(&self, args: &[&str], reasons: &[&str]) {
        let result = self.json(args, 3);
        for reason in reasons {
            assert!(
                result["summary"]["message"]
                    .as_str()
                    .unwrap()
                    .contains(reason),
                "{result}"
            );
        }
    }

    fn recorded(
        &self,
        run: impl FnOnce(),
        mut respond: impl FnMut(&Value) -> Value + Send,
    ) -> Vec<Value> {
        // Also release the listener when an assertion in the CLI caller fails.
        struct Close<'a>(&'a Path);
        impl Drop for Close<'_> {
            fn drop(&mut self) {
                let _ = UnixStream::connect(self.0);
            }
        }
        let socket = self.state.join("vz.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let calls = thread::scope(|scope| {
            let handler = scope.spawn(move || {
                let mut calls = Vec::new();
                for stream in listener.incoming() {
                    let mut stream = stream.unwrap();
                    let mut line = String::new();
                    if BufReader::new(&stream).read_line(&mut line).unwrap() == 0 {
                        break;
                    }
                    let request: Value = serde_json::from_str(&line).unwrap();
                    let mut result = respond(&request);
                    result["id"] = request["id"].clone();
                    writeln!(stream, "{result}").unwrap();
                    calls.push(request);
                }
                calls
            });
            let close = Close(&socket);
            run();
            drop(close);
            handler.join().unwrap()
        });
        fs::remove_file(socket).unwrap();
        calls
    }
}

#[test]
fn identical_checkouts_and_stores_produce_the_same_portable_bytes() {
    let a = Lab::new();
    let b = Lab::new();
    for lab in [&a, &b] {
        lab.config(json!({
            "app":{"path": lab.checkout, "hooks":{"preApply":[format!("echo {SECRET} > ran-hook")]}},
            "upstream":{"url":format!("file://{}", lab.checkout.display()), "branch":"main"}
        }));
        let yaml = fs::read(lab.project.join(CONFIG)).unwrap();
        let lock = lab.lock();
        assert_eq!(lock["apiVersion"], "vzctl.dev/stack-lock/v1");
        assert_eq!(lock["sources"]["app"]["commit"], lab.commit);
        assert_eq!(lock["sources"]["upstream"]["commit"], lab.commit);
        assert_eq!(lock["images"]["stock"]["sha256"], digest(RAW));
        assert_eq!(
            lock["images"]["stock"]["upstream_digest"],
            format!("sha512:{}", "e".repeat(128))
        );
        assert!(lock["images"]["stock"].get("tag").is_none());
        assert!(lock["images"]["stock"].get("sealed_sha256").is_none());
        assert_eq!(lock["images"]["custom"]["tag"], "v1");
        assert_eq!(lock["images"]["custom"]["sealed_sha256"], digest(SEALED));
        let text = String::from_utf8(lab.bytes()).unwrap();
        assert_eq!(serde_json::from_str::<Value>(&text).unwrap(), lock);
        for forbidden in [
            lab.root.path().to_str().unwrap(),
            SECRET,
            "://",
            "marker",
            "hook",
        ] {
            assert!(!text.contains(forbidden), "{text}");
        }
        let inode = fs::metadata(lab.project.join(LOCK)).unwrap().ino();
        assert_eq!(
            lab.json(&["stack", "lock", "--check", "--config", CONFIG], 0)["change"],
            "verified"
        );
        assert_eq!(lab.json(&["stack", "lock"], 0)["change"], "unchanged");
        assert_eq!(fs::metadata(lab.project.join(LOCK)).unwrap().ino(), inode);
        assert_eq!(fs::read(lab.project.join(CONFIG)).unwrap(), yaml);
        assert!(!lab.checkout.join("ran-hook").exists());
        assert_eq!(fs::read_dir(&lab.state).unwrap().count(), 0);
    }
    assert_eq!(a.bytes(), b.bytes());
}

#[test]
fn fork_preserves_source_pins_and_resolves_the_feature_checkout_separately() {
    let lab = Lab::new();
    fs::rename(&lab.checkout, lab.project.join("app")).unwrap();
    lab.config(json!({"app": {"path": "./app", "branch": "auto"}}));
    let original = lab.lock();
    assert_eq!(original["sources"]["app"]["commit"], lab.commit);
    let source_bytes = lab.bytes();

    let target = lab.root.path().join("feature");
    let app = target.join("app");
    fs::create_dir_all(&app).unwrap();
    git(&app, &["init", "-q", "-b", "feature"]);
    let feature_commit = commit(&app, "app", b"feature changes");
    let fork = [
        "stack",
        "fork",
        "--name",
        "feature",
        "--output",
        "../feature",
    ];
    lab.json(&[&fork[..], &["--dry-run"]].concat(), 0);
    assert!(!target.join(CONFIG).exists());
    assert!(!target.join(LOCK).exists());
    lab.json(&fork, 0);
    assert!(target.join(CONFIG).is_file());
    assert!(!target.join(LOCK).exists());
    lab.reject(
        &["stack", "lock", "-C", "../feature", "--check"],
        &["missing lockfile"],
    );

    let result = lab.json(&["stack", "lock", "-C", "../feature"], 0);
    let pins = &result["lock"];
    assert_eq!(pins["sources"]["app"]["commit"], feature_commit);
    assert_ne!(pins["sources"], original["sources"]);
    assert_eq!(pins["images"], original["images"]);
    lab.json(&["stack", "lock", "-C", "../feature", "--check"], 0);
    lab.json(&["stack", "lock", "--check"], 0);
    assert_eq!(lab.bytes(), source_bytes);
}

#[test]
fn moved_head_and_changed_files_stop_all_locked_commands_before_any_rpc() {
    let lab = Lab::new();
    lab.lock();
    let old = lab.bytes();
    let head = commit(&lab.checkout, "app", b"v2");
    replace_read_only(&lab.sealed(), b"modified");
    replace_read_only(&lab.raw(), b"not in manifest");
    let index = fs::read(lab.checkout.join(".git/index")).unwrap();
    let calls = lab.recorded(
        || {
            for args in [
                &["stack", "lock", "--check"][..],
                &["plan", "--locked"],
                &["apply", "--force", "--locked"],
                &["apply", "--resume", "--locked"],
            ] {
                lab.reject(
                    args,
                    &[
                        "sources.app",
                        &head,
                        "images.custom: sealed file SHA-256",
                        "images.stock: pull object SHA-256",
                    ],
                );
            }
            lab.reject(&["stack", "lock"], &["images.custom", "images.stock"]);
        },
        |_| panic!("lock drift must precede supervisor access"),
    );
    assert!(calls.is_empty());
    assert_eq!(lab.bytes(), old);
    assert_eq!(fs::read(lab.checkout.join(".git/index")).unwrap(), index);
    assert_eq!(git(&lab.checkout, &["rev-parse", "HEAD"]), head);
    assert_eq!(fs::read(lab.checkout.join("app")).unwrap(), b"v2");
    assert_eq!(fs::read(lab.sealed()).unwrap(), b"modified");
    assert!(!lab.state.join("vms").exists());
}

#[test]
fn remote_branch_is_exact_and_a_managed_clone_cannot_silently_disagree() {
    let lab = Lab::new();
    lab.config(
        json!({"managed":{"url": format!("file://{}",lab.checkout.display()), "branch":"main"}}),
    );
    let lock = lab.lock();
    assert_eq!(lock["sources"]["managed"]["commit"], lab.commit);
    let managed = lab.state.join("projects/lab/sources/managed");
    assert!(!managed.exists());
    git(
        &lab.project,
        &[
            "clone",
            "-q",
            lab.checkout.to_str().unwrap(),
            managed.to_str().unwrap(),
        ],
    );
    lab.json(&["stack", "lock", "--check"], 0);
    let next = commit(&lab.checkout, "app", b"new upstream");
    git(&lab.checkout, &["tag", "main", &lab.commit]);
    lab.reject(
        &["stack", "lock", "--check"],
        &["sources.managed", "different commits"],
    );
    assert_eq!(git(&managed, &["rev-parse", "HEAD"]), lab.commit);
    fs::rename(&managed, lab.state.join("away")).unwrap();
    lab.reject(
        &["stack", "lock", "--check"],
        &["sources.managed", "commit changed", &next],
    );
    assert_eq!(lab.lock()["sources"]["managed"]["commit"], next);
    assert!(!managed.exists());
}

#[test]
fn a_dirty_or_wrong_checkout_is_preserved_and_errors_never_expose_git_urls() {
    let lab = Lab::new();
    lab.lock();
    let before = lab.bytes();
    git(&lab.checkout, &["switch", "-qc", "feature"]);
    lab.reject(
        &["stack", "lock", "--check"],
        &["sources.app", "configured branch"],
    );
    git(&lab.checkout, &["switch", "-q", "main"]);
    fs::write(lab.checkout.join("app"), "staged edit").unwrap();
    git(&lab.checkout, &["add", "app"]);
    fs::write(lab.checkout.join("app"), "working tree edit").unwrap();
    let index = fs::read(lab.checkout.join(".git/index")).unwrap();
    lab.reject(
        &["apply", "--locked", "--force"],
        &["sources.app", "local changes"],
    );
    lab.reject(&["stack", "lock"], &["local changes"]);
    assert_eq!(fs::read(lab.checkout.join(".git/index")).unwrap(), index);
    assert_eq!(
        fs::read(lab.checkout.join("app")).unwrap(),
        b"working tree edit"
    );
    lab.config(json!({"gone":{"url":format!("file://{}/{SECRET}",lab.root.path().display()),"branch":"main"}}));
    lab.reject(
        &["stack", "lock"],
        &["sources.gone", "cannot resolve remote"],
    );
    assert_eq!(lab.bytes(), before);
}

#[test]
fn committing_only_the_lock_in_a_self_source_does_not_invalidate_it() {
    let lab = Lab::new();
    lab.config(json!({"self":{"path":"."}}));
    git(&lab.project, &["init", "-q", "-b", "main"]);
    git(&lab.project, &["add", CONFIG]);
    git(&lab.project, &["commit", "-qm", "config"]);
    let lock = lab.lock();
    let before = lab.bytes();
    let base = git(&lab.project, &["rev-parse", "HEAD"]);
    assert_eq!(lock["sources"]["self"]["commit"], base);
    git(&lab.project, &["add", LOCK]);
    git(&lab.project, &["commit", "-qm", "pins"]);
    lab.json(&["stack", "lock", "--check"], 0);
    assert_eq!(lab.lock(), lock);
    assert_eq!(lab.bytes(), before);
    git(&lab.project, &["commit", "-qm", "empty", "--allow-empty"]);
    lab.reject(&["plan", "--locked"], &["sources.self", "commit changed"]);
    commit(&lab.project, "source", b"new content");
    lab.reject(&["plan", "--locked"], &["sources.self", "commit changed"]);
}

#[test]
fn the_selected_tag_and_upstream_are_independently_pinned_and_updates_are_atomic() {
    let lab = Lab::new();
    lab.lock();
    let path = lab.project.join(LOCK);
    let mut previous = fs::File::open(&path).unwrap();
    let old = lab.bytes();
    replace_read_only(&lab.sealed(), b"rebaked");
    lab.edit_manifest(|m| m["tags"]["v1"]["sealed_image"]["sha256"] = json!(digest(b"rebaked")));
    lab.reject(
        &["stack", "lock", "--check"],
        &["images.custom: sealed SHA-256 changed"],
    );
    assert_eq!(lab.bytes(), old);
    assert_eq!(
        lab.lock()["images"]["custom"]["sealed_sha256"],
        digest(b"rebaked")
    );
    let mut still_open = Vec::new();
    previous.read_to_end(&mut still_open).unwrap();
    assert_eq!(still_open, old);
    assert_ne!(lab.bytes(), old);
    lab.edit_manifest(|m| m["source"]["digest"] = json!("d".repeat(128)));
    lab.reject(
        &["plan", "--locked"],
        &[
            "images.stock: upstream digest",
            "images.custom: upstream digest",
        ],
    );
    lab.edit_manifest(|m| m["tags"]["v1"]["sealed_image"]["marker"] = json!("/does/not/exist"));
    lab.reject(&["stack", "lock"], &["images.custom", "seal marker"]);
    lab.edit_manifest(|m| m["tags"]["v1"]["sealed"] = json!(false));
    lab.reject(&["stack", "lock"], &["missing sealed image"]);
}

#[test]
fn checking_never_repairs_or_replaces_a_missing_or_writable_base() {
    let lab = Lab::new();
    lab.lock();
    let before = lab.bytes();
    fs::set_permissions(lab.raw(), fs::Permissions::from_mode(0o644)).unwrap();
    fs::remove_file(lab.sealed()).unwrap();
    for args in [
        &["stack", "lock", "--check"][..],
        &["stack", "lock"],
        &["apply", "--locked"],
    ] {
        lab.reject(
            args,
            &[
                "images.stock: pull object must be read-only",
                "images.custom: missing image file",
            ],
        );
    }
    assert_eq!(fs::metadata(lab.raw()).unwrap().mode() & 0o777, 0o644);
    assert!(!lab.sealed().exists());
    assert_eq!(lab.bytes(), before);
}

#[test]
fn publication_preserves_concurrent_edits_to_the_config_or_lock() {
    let lab = Lab::new();
    let mut other = lab.lock();
    let before = lab.bytes();
    let original = fs::read_to_string(lab.project.join(CONFIG)).unwrap();
    // Replace a file on the first Git query, after vzctl read the old inputs.
    // No background writer, sleeps or real remote involved.
    let wrapper = lab.root.path().join("git");
    fs::write(
        &wrapper,
        r#"#!/bin/sh
if test -f "$REPLACEMENT"; then /bin/mv "$REPLACEMENT" "$TARGET" || exit 1; fi
PATH="$REAL_PATH"
exec git "$@"
"#,
    )
    .unwrap();
    fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o755)).unwrap();
    let replace = |target: &str, data: &str, reason: &str| {
        let path = std::env::var("PATH").unwrap();
        let replacement = lab.root.path().join("replacement");
        fs::write(&replacement, data).unwrap();
        let output = lab
            .command(&["stack", "lock", "--format", "json"])
            .env("REAL_PATH", &path)
            .env("PATH", format!("{}:{path}", lab.root.path().display()))
            .env("REPLACEMENT", replacement)
            .env("TARGET", lab.project.join(target))
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(3), "{output:?}");
        assert!(
            String::from_utf8_lossy(&output.stdout).contains(reason),
            "{output:?}"
        );
        assert_eq!(fs::read_to_string(lab.project.join(target)).unwrap(), data);
    };
    replace(
        CONFIG,
        &original.replace("branch: main", "branch: auto"),
        "stack changed",
    );
    assert_eq!(lab.bytes(), before);
    other["sources"]["app"]["commit"] = json!("f".repeat(40));
    replace(LOCK, &other.to_string(), "lockfile changed");
}

#[test]
fn a_retargeted_alias_requires_an_explicit_update_and_only_public_digests_are_accepted() {
    let lab = Lab::new();
    lab.lock();
    let before = lab.bytes();
    let bytes = b"new pull object";
    let sha = digest(bytes);
    let object = format!("objects/{sha}.raw");
    replace_read_only(&lab.images.join(&object), bytes);
    lab.edit_manifest(|m| {
        m["image"]["path"] = json!(object);
        m["image"]["sha256"] = json!(sha);
    });
    lab.reject(
        &["apply", "--locked"],
        &[
            "images.stock: pull SHA-256 changed",
            "images.custom: pull SHA-256 changed",
        ],
    );
    assert_eq!(lab.bytes(), before);
    lab.edit_manifest(|m| m["source"]["digest"] = json!(SECRET));
    lab.reject(&["stack", "lock"], &["invalid upstream digest"]);
    assert_eq!(lab.bytes(), before);
    lab.edit_manifest(|m| {
        m.as_object_mut().unwrap().remove("source");
    });
    let lock = lab.lock();
    assert_eq!(lock["images"]["stock"]["sha256"], sha);
    assert!(lock["images"]["stock"].get("upstream_digest").is_none());
    assert_eq!(lock["images"]["custom"]["sealed_sha256"], digest(SEALED));
    lab.edit_manifest(|m| m["canonical_alias"] = json!(format!("/private/tmp/{SECRET}")));
    lab.reject(&["stack", "lock"], &["invalid canonical alias"]);
}

#[test]
fn missing_extra_invalid_and_future_locks_are_never_silently_refreshed() {
    let lab = Lab::new();
    let path = lab.project.join(LOCK);
    lab.reject(&["stack", "lock", "--check"], &["missing lockfile"]);
    lab.reject(&["apply", "--locked"], &["missing lockfile"]);
    assert!(!path.exists());
    let mut lock = lab.lock();
    let duplicate = lock.to_string().replace(
        r#""app":{"#,
        &format!(r#""app":{{"commit":"{SECRET}"}},"app":{{"#),
    );
    fs::write(&path, &duplicate).unwrap();
    lab.reject(&["stack", "lock", "--check"], &["duplicate"]);
    lab.reject(&["stack", "lock"], &["duplicate"]);
    assert_eq!(lab.bytes(), duplicate.as_bytes());
    lock["sources"]["old"] = lock["sources"]["app"].take();
    lock["sources"].as_object_mut().unwrap().remove("app");
    lock["images"].as_object_mut().unwrap().remove("stock");
    fs::write(&path, lock.to_string()).unwrap();
    lab.reject(
        &["plan", "--locked"],
        &[
            "sources.old: unexpected entry",
            "sources.app: missing entry",
            "images.stock: missing entry",
        ],
    );
    assert_eq!(lab.bytes(), lock.to_string().as_bytes());
    lock["apiVersion"] = json!("vzctl.dev/stack-lock/v99");
    fs::write(&path, lock.to_string()).unwrap();
    for args in [
        &["stack", "lock"][..],
        &["stack", "lock", "--check"],
        &["apply", "--locked"],
    ] {
        lab.reject(args, &["unsupported apiVersion", "stack-lock/v1"]);
    }
    assert_eq!(lab.bytes(), lock.to_string().as_bytes());
    fs::write(&path, "{invalid").unwrap();
    lab.reject(&["stack", "lock", "--check"], &[LOCK]);
    fs::remove_file(&path).unwrap();
    symlink(lab.project.join(CONFIG), &path).unwrap();
    lab.reject(&["stack", "lock"], &["regular file"]);
    assert!(path.is_symlink());
}

#[test]
fn cli_help_and_flag_scope() {
    let lab = Lab::new();
    for args in [["stack", "help"], ["plan", "help"], ["apply", "help"]] {
        let output = lab.cli(&args);
        assert!(output.status.success());
        assert!(String::from_utf8_lossy(&output.stdout).contains("--locked"));
    }
    let help = lab.cli(&["stack", "lock", "--help"]);
    assert!(help.status.success());
    assert!(String::from_utf8_lossy(&help.stdout).contains("--check"));
    for args in [
        &["stack", "lock", "--unknown"][..],
        &["stack", "lock", "-C", "--check"],
        &["apply", "--locked", "--abort"],
        &["up", "--locked"],
        &["diff", "--locked"],
    ] {
        lab.json(args, 2);
    }
    assert!(!lab.project.join(LOCK).exists());
}

fn initial_response(request: &Value) -> Value {
    match request["method"].as_str().unwrap() {
        "stack.inspect" => json!({"result":{"resources": [], "journal":null}}),
        "net.list" => json!({"result":{"networks": [], "attachments":[]}}),
        "stack.register" => json!({"result":{}}),
        // Stop the test before any real step. No lease, network or VM exists.
        "stack.begin" => json!({"error":{"code":6,"message":"fixture lease held"}}),
        other => panic!("unexpected RPC {other}"),
    }
}

fn begin_hash(lab: &Lab, args: &[&str]) -> String {
    let calls = lab.recorded(
        || {
            lab.json(args, 6);
        },
        initial_response,
    );
    let begin = calls.last().unwrap();
    assert_eq!(begin["method"], "stack.begin");
    begin["params"]["desired_hash"].as_str().unwrap().to_owned()
}

#[test]
fn matching_pins_allow_plan_and_apply_and_unlocked_workflows_ignore_the_file() {
    let lab = Lab::new();
    let plain = begin_hash(&lab, &["apply"]);
    lab.lock();
    let locked = begin_hash(&lab, &["apply", "--locked"]);
    assert_ne!(locked, plain);
    let calls = lab.recorded(
        || {
            let plan = lab.json(&["plan", "--locked"], 0);
            assert!(plan["actions"]
                .as_array()
                .unwrap()
                .iter()
                .any(|a| a["name"] == "lab/web"));
        },
        initial_response,
    );
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[0]["method"], "stack.inspect");
    assert_eq!(calls[1]["method"], "net.list");
    fs::write(lab.project.join(LOCK), "invalid lockfile").unwrap();
    fs::write(lab.checkout.join("app"), "do not touch").unwrap();
    fs::remove_file(lab.alias()).unwrap();
    assert_eq!(begin_hash(&lab, &["apply"]), plain);
    lab.recorded(
        || {
            lab.json(&["plan"], 0);
        },
        initial_response,
    );
    assert_eq!(lab.bytes(), b"invalid lockfile");
    assert_eq!(fs::read(lab.checkout.join("app")).unwrap(), b"do not touch");
}

#[test]
fn the_lock_is_rechecked_after_inspection_before_registering_or_acquiring_a_lease() {
    let lab = Lab::new();
    lab.lock();
    let calls = lab.recorded(
        || lab.reject(&["apply", "--locked"], &["images.stock"]),
        |request| {
            assert_eq!(request["method"], "stack.inspect");
            replace_read_only(&lab.raw(), b"changed during inspect");
            initial_response(request)
        },
    );
    assert_eq!(calls.len(), 1);
    lab.images();
    let calls = lab.recorded(
        || lab.reject(&["apply", "--locked"], &["images.custom"]),
        |request| {
            if request["method"] == "net.list" {
                replace_read_only(&lab.sealed(), b"changed during net.list");
            }
            initial_response(request)
        },
    );
    assert_eq!(calls.len(), 2);
}

#[test]
fn a_branch_move_after_the_lease_stops_apply_before_the_first_network_change() {
    let lab = Lab::new();
    lab.lock();
    let lock = lab.bytes();
    let mut lease = false;
    let calls = lab.recorded(
        || lab.reject(&["apply", "--locked"], &["sources.app: commit changed"]),
        |request| match request["method"].as_str().unwrap() {
            "stack.begin" => {
                lease = true;
                json!({"result":{"id":"fixture"}})
            }
            "stack.step" | "stack.heartbeat" => json!({"result":{}}),
            "net.list" if lease => {
                commit(&lab.checkout, "app", b"v2");
                initial_response(request)
            }
            _ => initial_response(request),
        },
    );
    let last = calls.last().unwrap();
    assert_eq!(last["method"], "stack.step");
    assert_eq!(last["params"]["step"], "ensure_nets");
    assert_eq!(last["params"]["status"], "failed");
    assert_eq!(lab.bytes(), lock);
    assert_eq!(fs::read(lab.checkout.join("app")).unwrap(), b"v2");
    assert!(!lab.state.join("vms").exists());
}

#[test]
fn locked_resume_cannot_turn_a_purge_journal_into_an_apply() {
    let lab = Lab::new();
    lab.lock();
    let calls = lab.recorded(
        || {
            let error = lab.json(
                &["apply", "--locked", "--resume", "--journal-id", "purge"],
                5,
            );
            assert!(error["summary"]["message"]
                .as_str()
                .unwrap()
                .contains("same --locked setting"));
        },
        |request| {
            assert_eq!(request["method"], "stack.inspect");
            json!({"result":{"resources":[], "journal":{
                "id":"purge","step":"stop_vms","status":"failed",
                "payload":json!({"desired_hash":"old","mode":"down","purge":true}).to_string()
            }}})
        },
    );
    assert_eq!(calls.len(), 1);
}

#[test]
fn resume_requires_the_original_lock_and_can_finish_with_unchanged_pins() {
    let lab = Lab::new();
    lab.lock();
    let locked = begin_hash(&lab, &["apply", "--locked"]);
    let respond = |request: &Value| match request["method"].as_str().unwrap() {
        "stack.inspect" => json!({"result":{"resources":[], "journal":{
            "id":"test","step":"release_lease", "status":"failed",
            "payload":json!({"desired_hash":locked, "mode":"apply","purge":false}).to_string()
        }}}),
        "stack.journal.resume" => {
            assert_eq!(request["params"]["desired_hash"], locked);
            assert_eq!(request["params"]["expected_journal_id"], "test");
            json!({"result":{"id":"test", "step":"release_lease"}})
        }
        "stack.step" | "stack.heartbeat" | "stack.finish" => json!({"result":{}}),
        _ => initial_response(request),
    };
    let calls = lab.recorded(
        || {
            let plan = lab.json(&["plan", "--locked"], 0);
            assert_eq!(plan["journal"]["locked"], true);
            assert_eq!(plan["journal"]["resumable"], true);
            let result = lab.json(
                &["apply", "--locked", "--resume", "--journal-id", "test"],
                0,
            );
            assert_eq!(result["journal"]["status"], "done");
        },
        respond,
    );
    assert_eq!(calls.last().unwrap()["method"], "stack.finish");
    let calls = lab.recorded(
        || {
            lab.json(&["apply", "--resume"], 5);
        },
        respond,
    );
    assert_eq!(calls.len(), 1);
    commit(&lab.checkout, "app", b"v2");
    lab.lock();
    let calls = lab.recorded(
        || {
            lab.json(&["apply", "--locked", "--resume"], 5);
        },
        respond,
    );
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0]["method"], "stack.inspect");
}
