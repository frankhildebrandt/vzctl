//! `vzctl docker default config …` against an isolated state dir.
use serde_json::Value;
use std::fs;
use std::io::Write;
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};

struct State(PathBuf);

impl State {
    fn new() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "vz-default-docker-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir(&path).unwrap();
        Self(path)
    }

    fn settings_file(&self) -> Option<String> {
        fs::read_to_string(self.0.join("config/default-docker.yaml")).ok()
    }

    /// Runs `vzctl docker default config <args> --format json` with `stdin`.
    fn config(&self, args: &[&str], stdin: &str) -> Output {
        let mut child = Command::new(env!("CARGO_BIN_EXE_vzctl"))
            .args(["docker", "default", "config"])
            .args(args)
            .args(["--format", "json"])
            .env("VZCTL_STATE_DIR", &self.0)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(stdin.as_bytes())
            .unwrap();
        child.wait_with_output().unwrap()
    }

    /// The envelope of a run that must end with `code` as `command`.
    fn envelope(&self, args: &[&str], stdin: &str, command: &str, code: i32) -> Value {
        let output = self.config(args, stdin);
        assert_eq!(output.status.code(), Some(code), "{output:?}");
        let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(envelope["command"], command);
        assert_eq!(envelope["exit_code"], code);
        assert_eq!(output.stderr.is_empty(), code == 0, "{output:?}");
        envelope
    }
}

impl Drop for State {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[test]
fn show_reports_defaults_until_a_key_is_set() {
    let state = State::new();
    let shown = state.envelope(&["show"], "", "docker.default.config.show", 0);
    assert_eq!(shown["summary"]["exists"], false);
    assert_eq!(shown["summary"]["settings"]["idleStop"], "30m");
    assert!(state.settings_file().is_none());

    let set = state.envelope(
        &["set", "memory", "8GiB"],
        "",
        "docker.default.config.set",
        0,
    );
    assert_eq!(set["summary"]["settings"]["memory"], "8GiB");
    let shown = state.envelope(&["show"], "", "docker.default.config.show", 0);
    assert_eq!(shown["summary"]["exists"], true);
    assert_eq!(shown["summary"]["settings"]["memory"], "8GiB");
}

#[test]
fn invalid_values_exit_3_and_keep_the_file() {
    let state = State::new();
    state.envelope(&["set", "cpus", "4"], "", "docker.default.config.set", 0);
    let before = state.settings_file();
    let failed = state.envelope(&["set", "cpus", "999"], "", "docker.default.config.set", 3);
    assert!(failed["summary"]["issues"][0]
        .as_str()
        .unwrap()
        .starts_with("cpus:"));
    state.envelope(
        &["replace", "--stdin"],
        "trim: sometimes\n",
        "docker.default.config.replace",
        3,
    );
    assert_eq!(state.settings_file(), before);
}

#[test]
fn replace_takes_what_show_prints_and_unset_restores_a_default() {
    let state = State::new();
    let mut settings = state.envelope(&["show"], "", "docker.default.config.show", 0)["summary"]
        ["settings"]
        .clone();
    settings["idleStop"] = "0".into();
    let body = settings.to_string();
    let replaced = state.envelope(
        &["replace", "--stdin"],
        &body,
        "docker.default.config.replace",
        0,
    );
    assert_eq!(replaced["summary"]["settings"], settings);
    let unset = state.envelope(&["unset", "idleStop"], "", "docker.default.config.unset", 0);
    assert_eq!(unset["summary"]["settings"]["idleStop"], "30m");
}

#[test]
fn unknown_subcommands_are_usage_errors() {
    let state = State::new();
    state.envelope(&["edit"], "", "docker.default", 2);
}
