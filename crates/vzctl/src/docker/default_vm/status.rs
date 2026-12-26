//! `vzctl docker default status`: state, sizes and activity in one document.
use super::activity::Activity;
use super::autosize;
use super::lifecycle::Presence;
use super::maintain::{self, Record};
use super::ports;
use super::settings::{Settings, Size};
use super::sizing;
use super::state_file;
use crate::units::{format_gib, format_mib};
use serde_json::{json, Value};

/// Everything the status reports on.
pub(super) struct Inputs<'a> {
    pub(super) presence: Presence,
    pub(super) settings: &'a Settings,
    pub(super) manifest: Option<&'a Value>,
    pub(super) activity: &'a Activity,
    pub(super) maintenance: &'a Record,
    pub(super) sizing: &'a sizing::Record,
    pub(super) ports: &'a ports::Record,
}

/// Status as JSON. `active` holds the sizes the VM was created or last
/// resized with, `learned` the size it takes at its next start (with the
/// reasons), `memoryOpen` the memory the running guest opened so far, `configured` the settings (`auto` or a fixed size).
pub(super) fn document(inputs: &Inputs) -> Value {
    let Inputs {
        presence,
        settings,
        manifest,
        activity,
        maintenance,
        sizing,
        ports,
    } = *inputs;
    let configured = settings.to_json();
    let active = manifest.and_then(autosize::active);
    let learned = active.map(|active| autosize::next(settings, active, sizing));
    json!({
        "vmId": super::host::vm_id(),
        "state": presence.as_str(),
        "enabled": settings.enabled,
        "image": settings.image,
        "idleStop": configured["idleStop"],
        "idleStopAt": (presence == Presence::Running)
            .then(|| idle_stop_at(settings, activity))
            .flatten(),
        "resources": {
            "configured": {
                "cpus": configured["cpus"],
                "memory": configured["memory"],
                "disk": configured["disk"],
            },
            "active": active.map(size_json),
            "memoryOpen": sizing.memory_open_mib
                .filter(|_| presence == Presence::Running)
                .map(format_mib),
            "learned": learned.map(|learned| {
                let mut size = size_json(learned.size);
                size["reasons"] = json!(learned.reasons);
                size
            }),
        },
        "activity": activity,
        "maintenance": maintenance,
        "shares": settings.shares,
        "ports": ports.ports,
    })
}

/// The earliest time idle-stop may stop the running VM: the last use plus
/// `idleStop`. Running containers or load keep it up longer; `None` when
/// idle-stop is off or the VM was never used.
fn idle_stop_at(settings: &Settings, activity: &Activity) -> Option<String> {
    if settings.idle_stop.is_zero() {
        return None;
    }
    let last_used = state_file::parse_timestamp(activity.last_used.as_deref())?;
    state_file::timestamp(last_used + settings.idle_stop).ok()
}

fn size_json(size: Size) -> Value {
    json!({
        "cpus": size.cpus,
        "memory": format_mib(size.memory_mib),
        "disk": format_gib(size.disk_gib),
    })
}

/// Human form of [`document`].
pub(super) fn print_human(status: &Value) {
    println!(
        "{}: {}",
        status["vmId"].as_str().unwrap_or("?"),
        status["state"].as_str().unwrap_or("?")
    );
    if status["enabled"] == false {
        println!("  disabled (enabled: false)");
    }
    println!("  image:      {}", text(&status["image"]));
    let resources = &status["resources"];
    for key in ["cpus", "memory", "disk"] {
        println!(
            "  {:<11} {} (next start: {}, configured: {})",
            format!("{key}:"),
            text(&resources["active"][key]),
            text(&resources["learned"][key]),
            text(&resources["configured"][key])
        );
    }
    for reason in resources["learned"]["reasons"]
        .as_array()
        .into_iter()
        .flatten()
    {
        println!("  next start: {}", text(reason));
    }
    if resources["memoryOpen"].is_string() {
        println!("  open:       {} of memory", text(&resources["memoryOpen"]));
    }
    let maintenance = &status["maintenance"];
    for (label, value) in [
        ("last used:", &status["activity"]["lastUsed"]),
        ("idle-stop:", &status["idleStopAt"]),
        ("last prune:", &maintenance["lastPrune"]),
        ("last trim:", &maintenance["lastTrim"]),
    ] {
        println!("  {label:<11} {}", text(value));
    }
    if maintenance["lastRun"].is_object() {
        println!(
            "  last run:   {}",
            maintain::message(&maintenance["lastRun"])
        );
    }
    for port in status["ports"].as_array().into_iter().flatten() {
        print_port(port);
    }
}

/// `127.0.0.1:8080 → web`, or why the Mac does not forward the port.
fn print_port(port: &Value) {
    let line = format!(
        "127.0.0.1:{}/{} → {}",
        text(&port["hostPort"]),
        text(&port["protocol"]),
        text(&port["container"])
    );
    match port["problem"].as_str() {
        Some(problem) => println!("  port:       {line} (not forwarded: {problem})"),
        None => println!("  port:       {line}"),
    }
}

/// A scalar as plain text; `-` when absent.
fn text(value: &Value) -> String {
    match value {
        Value::Null => "-".into(),
        Value::String(text) => text.clone(),
        other => other.to_string(),
    }
}
