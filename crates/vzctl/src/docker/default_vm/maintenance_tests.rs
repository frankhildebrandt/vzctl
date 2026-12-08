//! Maintenance decisions: when prune is due, when the VM is idle, and that
//! prune never touches volumes or used images.
use super::maintain::{message, Record};
use super::maintenance::{plan, prune_commands, reclaimed_bytes, Action, Facts, Load};
use super::settings::{Settings, Trim};
use super::state_file;
use super::tests::State;
use serde_json::json;
use std::time::Duration;
use time::{Duration as Span, OffsetDateTime};

fn now() -> OffsetDateTime {
    OffsetDateTime::from_unix_timestamp(1_800_000_000).unwrap()
}

/// Idle facts: pruned and used two days ago, nothing running, quiet guest.
fn idle() -> Facts {
    Facts {
        now: now(),
        last_prune: Some(now() - Span::hours(1)),
        last_used: Some(now() - Span::days(2)),
        running_containers: 0,
        load: Load {
            cpu_percent: Some(1.0),
            load1: Some(0.05),
        },
    }
}

#[test]
fn prune_is_due_after_every_or_when_never_run_or_forced() {
    let settings = Settings::default();
    let mut facts = idle();
    facts.running_containers = 1;
    assert!(plan(&settings, &facts, false).actions.is_empty());
    assert_eq!(
        plan(&settings, &facts, true).actions,
        [Action::Prune, Action::Trim]
    );
    facts.last_prune = Some(now() - Span::hours(24));
    assert_eq!(plan(&settings, &facts, false).actions[0], Action::Prune);
    facts.last_prune = None;
    assert_eq!(plan(&settings, &facts, false).actions[0], Action::Prune);
}

#[test]
fn trim_follows_prune_unless_never() {
    let settings = Settings {
        trim: Trim::Never,
        ..Settings::default()
    };
    let mut facts = idle();
    facts.running_containers = 1;
    assert_eq!(plan(&settings, &facts, true).actions, [Action::Prune]);
}

#[test]
fn an_idle_vm_is_stopped() {
    let result = plan(&Settings::default(), &idle(), false);
    assert_eq!(result.actions, [Action::Stop]);
    assert_eq!(result.kept_because, None);
}

/// Turns the idle facts into a busy variant.
type Change = fn(&mut Facts);

#[test]
fn running_containers_recent_use_busy_cpu_or_unknown_load_keep_it_up() {
    let settings = Settings::default();
    let cases: [(Change, &str); 5] = [
        (|f| f.running_containers = 2, "containers are running"),
        (
            |f| f.last_used = Some(now() - Span::minutes(29)),
            "used recently",
        ),
        (|f| f.load.cpu_percent = Some(55.0), "CPU busy"),
        (|f| f.load.load1 = Some(1.2), "CPU busy"),
        (|f| f.load = Load::default(), "guest load unknown"),
    ];
    for (change, reason) in cases {
        let mut facts = idle();
        change(&mut facts);
        let result = plan(&settings, &facts, false);
        assert!(!result.actions.contains(&Action::Stop), "{reason}");
        assert_eq!(result.kept_because, Some(reason));
    }
    let never = Settings {
        idle_stop: Duration::ZERO,
        ..Settings::default()
    };
    assert_eq!(
        plan(&never, &idle(), false).kept_because,
        Some("idleStop is 0")
    );
}

#[test]
fn never_used_counts_as_long_ago() {
    let mut facts = idle();
    facts.last_used = None;
    assert!(plan(&Settings::default(), &facts, false)
        .actions
        .contains(&Action::Stop));
}

#[test]
fn prune_never_removes_volumes_or_used_images() {
    let commands = prune_commands(&Settings::default());
    assert_eq!(commands.len(), 3);
    for command in &commands {
        assert_eq!(command[..3], ["sudo", "-n", "docker"]);
        for forbidden in ["--volumes", "-a", "--all"] {
            assert!(!command.iter().any(|arg| arg == forbidden), "{command:?}");
        }
    }
    assert_eq!(commands[0].last().unwrap(), "until=86400s");
    assert_eq!(commands[2].last().unwrap(), "until=604800s");
}

#[test]
fn reclaimed_space_is_read_from_docker_output() {
    let container = "Deleted Containers:\nabc\n\nTotal reclaimed space: 1.5MB\n";
    let builder = "ID\tRECLAIMABLE\tSIZE\nxyz\ttrue\t2GB\nTotal:\t2.25GB\n";
    assert_eq!(reclaimed_bytes(container), 1_500_000);
    assert_eq!(reclaimed_bytes(builder), 2_250_000_000);
    assert_eq!(reclaimed_bytes("Total reclaimed space: 0B\n"), 0);
    assert_eq!(reclaimed_bytes("nothing"), 0);
}

#[test]
fn messages_name_actions_space_and_reason() {
    let report = json!({
        "skipped": null, "dryRun": false, "actions": ["prune", "trim"],
        "keptBecause": "used recently",
        "reclaimed": { "dockerBytes": 1_200_000_000u64, "hostBytes": 900_000_000u64 },
    });
    assert_eq!(
        message(&report),
        "default/docker: prune, trim: 1.20 GB from Docker, 0.90 GB on the host; kept running: used recently"
    );
    assert_eq!(
        message(&json!({ "skipped": "stopped" })),
        "default/docker skipped: stopped"
    );
}

#[test]
fn record_round_trips_through_its_state_file() {
    let state = State::new();
    let path = state_file::path(&state.0, "maintenance.json");
    let record: Record = state_file::read(&path);
    assert_eq!(record, Record::default());
    state_file::update(&path, |record: &mut Record| {
        record.last_prune = Some("2026-12-05T00:00:00Z".into())
    })
    .unwrap();
    let record: Record = state_file::read(&path);
    assert_eq!(record.last_prune.as_deref(), Some("2026-12-05T00:00:00Z"));
}
