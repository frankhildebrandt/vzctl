use super::*;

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
        "updated_at": journal["updated_at"],
        "resumable": payload["desired_hash"].as_str() == Some(desired_digest),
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
    hint.push_str(if resumable {
        "\n  config unchanged: `vzctl apply --resume` continues it, `vzctl apply --abort` drops it"
    } else {
        "\n  config changed since: resume is not possible; `vzctl apply --abort`, then `vzctl apply`"
    });
    Some(hint)
}
