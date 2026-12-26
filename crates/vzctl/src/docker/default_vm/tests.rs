use super::parse;
use super::settings::{Bounds, Settings, Sizing, Trim};
use super::store::{self, StoreError};
use super::{foreign_vms, implied_vm_key, PROJECT, VM};
use serde_json::json;
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

static NEXT: AtomicU64 = AtomicU64::new(0);

/// A fresh state dir; removed when dropped.
pub(super) struct State(pub(super) PathBuf);

impl State {
    pub(super) fn new() -> Self {
        let dir = std::env::temp_dir().join(format!(
            "vzctl-default-docker-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }

    fn file(&self) -> Option<String> {
        fs::read_to_string(store::path(&self.0)).ok()
    }
}

impl Drop for State {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn yaml(text: &str) -> serde_yaml::Value {
    serde_yaml::from_str(text).unwrap()
}

#[test]
fn a_missing_file_means_the_documented_defaults() {
    let state = State::new();
    let (settings, exists) = store::load(&state.0).unwrap();
    assert!(!exists);
    assert_eq!(settings, Settings::default());
    assert_eq!(
        settings.to_json(),
        json!({"enabled":true,"image":"ubuntu-latest","cpus":"auto","memory":"auto","disk":"auto",
            "autosize":{"cpus":[2,6],"memory":["2GiB","12GiB"],"disk":["40G","200G"]},
            "idleStop":"30m","prune":{"every":"24h","stoppedContainersAfter":"24h","buildCacheAfter":"168h"},
            "trim":"afterPrune","shares":["~"]})
    );
}

#[test]
fn the_canonical_json_reads_back_to_the_same_settings() {
    let mut settings = Settings {
        cpus: Sizing::Fixed(4),
        memory_mib: Sizing::Fixed(1536),
        disk_gib: Sizing::Fixed(80),
        idle_stop: Duration::ZERO,
        trim: Trim::Never,
        ..Settings::default()
    };
    settings.autosize.memory_mib = Bounds {
        min: 1024,
        max: 8192,
    };
    let text = serde_json::to_string(&settings.to_json()).unwrap();
    assert_eq!(parse::settings(&yaml(&text)).unwrap(), settings);
}

#[test]
fn every_invalid_value_is_reported_by_key() {
    let issues = parse::settings(&yaml(
        "cpus: 0\nmemory: 4XB\ndisk: auto\nimage: '../x'\nautosize: {memory: [8GiB, 2GiB], disk: [40G]}\n\
         idleStop: 1m\nprune: {every: 10m, other: 1h}\ntrim: always\nextra: 1\n",
    ))
    .unwrap_err();
    for key in [
        "cpus:",
        "memory:",
        "image:",
        "autosize.memory:",
        "autosize.disk:",
        "idleStop:",
        "prune.every:",
        "prune.other:",
        "trim:",
        "extra:",
    ] {
        assert!(
            issues.iter().any(|issue| issue.starts_with(key)),
            "{key} in {issues:?}"
        );
    }
    assert!(!issues.iter().any(|issue| issue.starts_with("disk:")));
}

#[test]
fn set_writes_only_the_chosen_keys_and_unset_restores_defaults() {
    let state = State::new();
    let settings = store::set(&state.0, "autosize.memory", "[2GiB, 16GiB]").unwrap();
    assert_eq!(
        settings.autosize.memory_mib,
        Bounds {
            min: 2048,
            max: 16384
        }
    );
    store::set(&state.0, "cpus", "4").unwrap();
    store::set(&state.0, "idleStop", "0").unwrap();
    let file = state.file().unwrap();
    assert!(file.starts_with("# Default Docker VM settings"));
    assert!(!file.contains("prune"), "{file}");
    let (loaded, exists) = store::load(&state.0).unwrap();
    assert!(exists);
    assert_eq!(loaded.cpus, Sizing::Fixed(4));
    assert_eq!(loaded.idle_stop, Duration::ZERO);

    store::unset(&state.0, "autosize.memory").unwrap();
    assert!(!state.file().unwrap().contains("autosize"));
    assert_eq!(store::unset(&state.0, "cpus").unwrap().cpus, Sizing::Auto);
}

#[test]
fn invalid_edits_leave_the_file_untouched() {
    let state = State::new();
    store::set(&state.0, "memory", "8GiB").unwrap();
    let before = state.file();
    for (key, value) in [
        ("memory", "lots"),
        ("nope", "1"),
        ("cpus.x", "1"),
        ("", "1"),
        ("autosize.", "1"),
    ] {
        assert!(
            matches!(
                store::set(&state.0, key, value),
                Err(StoreError::Invalid(_))
            ),
            "{key}={value}"
        );
    }
    assert!(matches!(
        store::replace(&state.0, "[1, 2]"),
        Err(StoreError::Invalid(_))
    ));
    assert!(matches!(
        store::replace(&state.0, "{trim: x}"),
        Err(StoreError::Invalid(_))
    ));
    assert_eq!(state.file(), before);
}

#[test]
fn replace_accepts_the_json_that_show_prints() {
    let state = State::new();
    let wanted = Settings {
        memory_mib: Sizing::Fixed(8192),
        ..Settings::default()
    };
    let body = serde_json::to_string(&wanted.to_json()).unwrap();
    assert_eq!(store::replace(&state.0, &body).unwrap(), wanted);
    assert_eq!(store::load(&state.0).unwrap().0, wanted);
}

#[test]
fn overrides_hold_only_the_keys_in_the_file() {
    let state = State::new();
    assert_eq!(store::overrides(&state.0).unwrap(), serde_json::json!({}));
    store::set(&state.0, "prune.every", "12h").unwrap();
    store::set(&state.0, "cpus", "4").unwrap();
    assert_eq!(
        store::overrides(&state.0).unwrap(),
        serde_json::json!({ "prune": { "every": "12h" }, "cpus": 4 })
    );
}

#[test]
fn only_other_vms_of_the_default_project_are_foreign() {
    let inventory = json!([{"vm_id":"default/docker"},{"vm_id":"default/old"},
        {"vm_id":"lab/docker"},{"vm_id":"defaults/x"},{"vm_id":"flat"}]);
    assert_eq!(foreign_vms(&inventory), ["default/old"]);
    assert_eq!(implied_vm_key(PROJECT, None), Some(VM));
    assert_eq!(implied_vm_key(PROJECT, Some("old")), Some("old"));
    assert_eq!(implied_vm_key("lab", None), None);
}

#[test]
fn shares_are_folders_below_users_or_volumes() {
    let state = State::new();
    // YAML reads a bare `~` as null; it still means the home folder.
    let settings = store::set(&state.0, "shares", "[~, /Volumes/Data]").unwrap();
    assert_eq!(settings.shares, ["~", "/Volumes/Data"]);
    assert_eq!(
        store::load(&state.0).unwrap().0.shares,
        ["~", "/Volumes/Data"]
    );
    for value in ["[/etc]", "[/Users]", "~", "/Volumes/Data"] {
        let error = store::set(&state.0, "shares", value).unwrap_err();
        assert!(matches!(error, store::StoreError::Invalid(_)), "{value}");
    }
}
