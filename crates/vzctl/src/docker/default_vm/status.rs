//! `vzctl docker default status`: state, sizes and activity in one document.
use super::activity::Activity;
use super::lifecycle::Presence;
use super::maintain::{self, Record};
use super::settings::Settings;
use super::units::{format_gib, format_mib};
use serde_json::{json, Value};

/// Status as JSON. `active` holds the sizes the VM was created or last
/// modified with; `configured` the settings (`auto` or a fixed size).
pub(super) fn document(
    presence: Presence,
    settings: &Settings,
    manifest: Option<&Value>,
    activity: &Activity,
    maintenance: &Record,
) -> Value {
    let configured = settings.to_json();
    json!({
        "vmId": super::host::vm_id(),
        "state": presence.as_str(),
        "enabled": settings.enabled,
        "image": settings.image,
        "resources": {
            "configured": {
                "cpus": configured["cpus"],
                "memory": configured["memory"],
                "disk": configured["disk"],
            },
            "active": manifest.map(active),
        },
        "activity": activity,
        "maintenance": maintenance,
    })
}

fn active(manifest: &Value) -> Value {
    let resources = &manifest["resources"];
    json!({
        "cpus": resources["cpus"],
        "memory": resources["memory_mib"].as_u64().map(format_mib),
        "disk": manifest["disks"]["root"]["size_gib"].as_u64().map(format_gib),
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
            "  {:<11} {} (configured: {})",
            format!("{key}:"),
            text(&resources["active"][key]),
            text(&resources["configured"][key])
        );
    }
    let maintenance = &status["maintenance"];
    for (label, value) in [
        ("last used:", &status["activity"]["lastUsed"]),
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
}

/// A scalar as plain text; `-` when absent.
fn text(value: &Value) -> String {
    match value {
        Value::Null => "-".into(),
        Value::String(text) => text.clone(),
        other => other.to_string(),
    }
}
