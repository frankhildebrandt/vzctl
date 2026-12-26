//! Decisions of `ensure`/`start` against a fake host, plus activity and status.
use super::activity::{self, Activity};
use super::lifecycle::{
    bring_up, presence_from, Host, Missing, Presence, Step, CREATE_TIMEOUT, START_TIMEOUT,
    STOP_TIMEOUT,
};
use super::settings::{Bounds, Settings, Size, Sizing};
use super::status;
use super::tests::State;
use crate::exit::{EXIT_OPERATION, EXIT_UNAVAILABLE};
use crate::failure::Failure;
use serde_json::json;
use std::cell::RefCell;
use std::time::Duration;

/// Records every call; `create` fails when `create_fails` is set.
struct FakeHost {
    presence: Result<Presence, u8>,
    create_fails: bool,
    resize_to: Option<Size>,
    calls: RefCell<Vec<String>>,
}

impl FakeHost {
    fn new(presence: Presence) -> Self {
        Self {
            presence: Ok(presence),
            create_fails: false,
            resize_to: None,
            calls: RefCell::default(),
        }
    }

    fn calls(&self) -> Vec<String> {
        self.calls.borrow().clone()
    }

    fn record(&self, call: String) {
        self.calls.borrow_mut().push(call);
    }
}

impl Host for FakeHost {
    fn presence(&self) -> Result<Presence, Failure> {
        self.record("presence".into());
        self.presence
            .map_err(|code| Failure::new(code, "supervisor unavailable"))
    }

    fn create(&self, image: &str, size: Size) -> Result<(), Failure> {
        self.record(format!(
            "create {image} {}/{}/{}",
            size.cpus, size.memory_mib, size.disk_gib
        ));
        if self.create_fails {
            return Err(Failure::new(EXIT_OPERATION, "no disk"));
        }
        Ok(())
    }

    fn start(&self) -> Result<(), Failure> {
        self.record("start".into());
        Ok(())
    }

    fn wait_ready(&self, timeout: Duration) -> Result<(), Failure> {
        self.record(format!("wait {}", timeout.as_secs()));
        Ok(())
    }

    fn wait_stopped(&self, timeout: Duration) -> Result<(), Failure> {
        self.record(format!("waitStopped {}", timeout.as_secs()));
        Ok(())
    }

    fn resize_target(&self, _: &Settings) -> Option<Size> {
        self.resize_to
    }

    fn resize(&self, target: Size) -> Result<(), Failure> {
        self.record(format!("resize {}/{}", target.cpus, target.memory_mib));
        Ok(())
    }
}

fn run(host: &FakeHost, settings: &Settings, missing: Missing) -> Result<Vec<Step>, Failure> {
    bring_up(host, settings, missing).map(|(_, steps)| steps)
}

#[test]
fn a_missing_vm_is_created_started_and_awaited() {
    let host = FakeHost::new(Presence::Missing);
    run(&host, &Settings::default(), Missing::Create).unwrap();
    let wait = format!("wait {}", CREATE_TIMEOUT.as_secs());
    assert_eq!(
        host.calls(),
        ["presence", "create ubuntu-latest 2/4096/60", "start", &wait]
    );
}

#[test]
fn start_reports_a_missing_vm_instead_of_creating_it() {
    let host = FakeHost::new(Presence::Missing);
    let failure = run(&host, &Settings::default(), Missing::Fail).unwrap_err();
    assert_eq!(failure.code, EXIT_OPERATION);
    assert!(failure.message.contains("docker default ensure"));
    assert_eq!(host.calls(), ["presence"]);
}

#[test]
fn a_stopped_vm_is_started_and_awaited() {
    let host = FakeHost::new(Presence::Stopped);
    run(&host, &Settings::default(), Missing::Create).unwrap();
    let wait = format!("wait {}", START_TIMEOUT.as_secs());
    assert_eq!(host.calls(), ["presence", "start", &wait]);
}

#[test]
fn a_stopped_vm_is_resized_before_it_starts() {
    let mut host = FakeHost::new(Presence::Stopped);
    host.resize_to = Some(Size {
        cpus: 3,
        memory_mib: 6144,
        disk_gib: 60,
    });
    run(&host, &Settings::default(), Missing::Create).unwrap();
    let wait = format!("wait {}", START_TIMEOUT.as_secs());
    assert_eq!(host.calls(), ["presence", "resize 3/6144", "start", &wait]);

    let mut running = FakeHost::new(Presence::Running);
    running.resize_to = host.resize_to;
    run(&running, &Settings::default(), Missing::Create).unwrap();
    assert_eq!(running.calls(), ["presence"], "a running VM keeps its size");
}

#[test]
fn a_starting_vm_is_only_awaited() {
    let host = FakeHost::new(Presence::Starting);
    run(&host, &Settings::default(), Missing::Create).unwrap();
    let wait = format!("wait {}", START_TIMEOUT.as_secs());
    assert_eq!(host.calls(), ["presence", &wait]);
}

#[test]
fn a_running_vm_needs_nothing() {
    let host = FakeHost::new(Presence::Running);
    let steps = run(&host, &Settings::default(), Missing::Create).unwrap();
    assert!(steps.is_empty());
    assert_eq!(host.calls(), ["presence"]);
}

#[test]
fn a_stopping_vm_is_awaited_then_started() {
    let host = FakeHost::new(Presence::Stopping);
    run(&host, &Settings::default(), Missing::Fail).unwrap();
    let stopped = format!("waitStopped {}", STOP_TIMEOUT.as_secs());
    let ready = format!("wait {}", START_TIMEOUT.as_secs());
    assert_eq!(host.calls(), ["presence", &stopped, "start", &ready]);
}

#[test]
fn a_disabled_vm_fails_before_the_supervisor_is_asked() {
    let host = FakeHost::new(Presence::Missing);
    let settings = Settings {
        enabled: false,
        ..Settings::default()
    };
    let failure = run(&host, &settings, Missing::Create).unwrap_err();
    assert_eq!(failure.code, EXIT_UNAVAILABLE);
    assert!(failure.message.contains("enabled: false"));
    assert!(host.calls().is_empty());
}

#[test]
fn supervisor_and_create_failures_stop_the_sequence() {
    let mut host = FakeHost::new(Presence::Missing);
    host.presence = Err(10);
    assert_eq!(
        run(&host, &Settings::default(), Missing::Create)
            .unwrap_err()
            .code,
        10
    );

    let mut host = FakeHost::new(Presence::Missing);
    host.create_fails = true;
    run(&host, &Settings::default(), Missing::Create).unwrap_err();
    assert_eq!(host.calls(), ["presence", "create ubuntu-latest 2/4096/60"]);
}

#[test]
fn the_bundle_tells_missing_from_stopped() {
    let running = json!([{ "vm_id": "default/docker", "state": "running" }]);
    let other = json!([{ "vm_id": "iq-store/docker", "state": "running" }]);
    assert_eq!(presence_from(false, &running), Presence::Missing);
    assert_eq!(presence_from(true, &other), Presence::Stopped);
    assert_eq!(presence_from(true, &running), Presence::Running);
    for state in ["starting", "stopping"] {
        let inventory = json!([{ "vm_id": "default/docker", "state": state }]);
        assert_eq!(presence_from(true, &inventory).as_str(), state);
    }
}

#[test]
fn auto_sizes_start_small_within_bounds_and_fixed_sizes_win() {
    let mut settings = Settings::default();
    assert_eq!(
        settings.start_size(),
        Size {
            cpus: 2,
            memory_mib: 4096,
            disk_gib: 60
        }
    );
    settings.autosize.memory_mib = Bounds {
        min: 1024,
        max: 3072,
    };
    settings.cpus = Sizing::Fixed(8);
    let size = settings.start_size();
    assert_eq!((size.cpus, size.memory_mib), (8, 3072));
}

#[test]
fn touch_records_use_even_over_a_broken_file() {
    let state = State::new();
    assert_eq!(activity::load(&state.0), Activity::default());
    let path = activity::path(&state.0);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(&path, "not json").unwrap();
    activity::touch(&state.0).unwrap();
    assert!(activity::load(&state.0).last_used.is_some());
}

#[test]
fn status_shows_configured_and_active_sizes() {
    let manifest = json!({
        "resources": { "cpus": 2, "memory_mib": 4096 },
        "disks": { "root": { "size_gib": 60 } },
    });
    let settings = Settings::default();
    let (activity, maintenance, sizing, ports) = Default::default();
    let inputs = |presence, manifest| status::Inputs {
        presence,
        settings: &settings,
        manifest,
        activity: &activity,
        maintenance: &maintenance,
        sizing: &sizing,
        ports: &ports,
    };
    let document = status::document(&inputs(Presence::Stopped, Some(&manifest)));
    assert_eq!(document["state"], "stopped");
    assert_eq!(document["resources"]["configured"]["memory"], "auto");
    assert_eq!(
        document["resources"]["active"],
        json!({ "cpus": 2, "memory": "4GiB", "disk": "60G" })
    );
    assert_eq!(document["activity"]["lastUsed"], serde_json::Value::Null);
    assert_eq!(
        document["maintenance"]["lastPrune"],
        serde_json::Value::Null
    );

    assert_eq!(document["resources"]["learned"]["memory"], "4GiB");
    assert_eq!(document["resources"]["memoryOpen"], serde_json::Value::Null);
    let missing = status::document(&inputs(Presence::Missing, None));
    assert_eq!(missing["resources"]["active"], serde_json::Value::Null);
    assert_eq!(missing["resources"]["learned"], serde_json::Value::Null);
}
