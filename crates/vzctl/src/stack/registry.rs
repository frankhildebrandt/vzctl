//! Announces stacks to the supervisor, whose registry the app lists.
use crate::config::{config_dir, config_path, Environment, CONFIG_FILE};
use crate::supervisor_rpc::{self, Timeouts};
use serde_json::json;
use std::path::Path;

/// Registers the stack of `config`. The registry only serves other clients, so
/// an absent or older supervisor never fails the command. Clients open stacks by
/// directory, hence a config with another file name stays unregistered.
pub(crate) fn announce(config: &Path, environment: &Environment, socket_path: &Path) {
    let file = config_path(config);
    if file.file_name().is_none_or(|name| name != CONFIG_FILE) {
        return;
    }
    let Ok(directory) = config_dir(&file).canonicalize() else {
        return;
    };
    let _ = supervisor_rpc::call(
        socket_path,
        "stack.register",
        json!({"path": directory, "name": environment.spec.project}),
        Timeouts::secs(5),
    );
}
