use super::*;

pub(super) const RESUME_PURGE_WARNING: &str =
    "WARNING: resuming down --purge permanently deletes VMs and their disks";

/// Summary of the stack's incomplete journal for `plan`: where it stopped,
/// why, and whether `apply --resume` can continue it. A journal is resumable
/// only while the desired config still has the hash it started with.
pub(super) fn journal_summary(state: &Value, desired_digest: &str) -> Value {
    let journal = &state["journal"];
    if journal.is_null() {
        return Value::Null;
    }
    let payload = journal["payload"]
        .as_str()
        .and_then(|raw| serde_json::from_str::<Value>(raw).ok())
        .unwrap_or(Value::Null);
    json!({
        "id": journal["id"],
        "generation": journal["generation"],
        "step": journal["step"],
        "status": journal["status"],
        "error": journal["error"],
        "mode": payload["mode"],
        "purge": payload["purge"].as_bool(),
        "updated_at": journal["updated_at"],
        "resumable": payload["desired_hash"].as_str() == Some(desired_digest)
            && (payload["purge"] != true || payload["purge_plan"].is_object()),
    })
}

/// Human hint for an incomplete journal in a `plan` summary; `None` when the
/// value is no such summary (e.g. a finished apply's journal).
pub(super) fn journal_hint(journal: &Value) -> Option<String> {
    let resumable = journal["resumable"].as_bool()?;
    let mut hint = format!(
        "incomplete journal {} at {} ({})",
        journal["id"].as_str().unwrap_or("?"),
        journal["step"].as_str().unwrap_or("?"),
        journal["status"].as_str().unwrap_or("?"),
    );
    if let Some(error) = journal["error"].as_str() {
        hint.push_str(&format!(": {error}"));
    }
    if journal["mode"] == "down" && journal["purge"] != false {
        hint.push_str("\n  ");
        hint.push_str(if journal["purge"] == true {
            RESUME_PURGE_WARNING
        } else {
            "WARNING: unknown purge flag. Verify whether down deletes disks before resuming"
        });
    }
    // Only suggest a command if the ID is safe to copy verbatim into a shell.
    let Some(id) = journal["id"].as_str().filter(|id| {
        !id.is_empty()
            && !id.starts_with('-')
            && id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    }) else {
        hint.push_str("\n  invalid journal ID. Inspect the current journal with `vzctl plan`");
        return Some(hint);
    };
    if resumable {
        hint.push_str(&format!(
            "\n  config unchanged: `vzctl apply --resume --journal-id {id}` continues it, `vzctl apply --abort --journal-id {id}` drops it"
        ));
    } else {
        hint.push_str(&format!(
            "\n  config changed or purge plan missing: resume is not possible; review `vzctl apply --abort --journal-id {id}`"
        ));
    }
    Some(hint)
}
