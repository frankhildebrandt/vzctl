use super::*;
use crate::supervisor_rpc::{self, ExitPolicy, RpcError, Timeouts};

pub(super) fn rpc_timeout_secs(method: &str, params: &Value) -> u64 {
    if method == "vm.start" {
        // Supervisor permits 5s old-helper release + 5s new-helper claim.
        // Leave transport/scheduling headroom so its result reaches the caller.
        20
    } else if method == "vm.exec" || method.starts_with("vm.agent.") {
        params
            .get("timeout_ms")
            .and_then(Value::as_u64)
            .map(|ms| (ms / 1000).saturating_add(10).max(15))
            .unwrap_or(40)
    } else {
        5
    }
}

pub(super) fn rpc(socket_path: &Path, method: &str, params: Value) -> Result<Value, Failure> {
    let timeout_secs = rpc_timeout_secs(method, &params);
    rpc_with_timeout(socket_path, method, params, timeout_secs)
}

pub(super) fn rpc_with_timeout(
    socket_path: &Path,
    method: &str,
    params: Value,
    timeout_secs: u64,
) -> Result<Value, Failure> {
    supervisor_rpc::call(
        socket_path,
        method,
        params,
        Timeouts::long_read(timeout_secs),
    )
    .map_err(|error| vm_failure(method, error))
}

fn is_guest_method(method: &str) -> bool {
    method == "vm.exec" || method.starts_with("vm.agent.")
}

/// Exit policy for VM-family methods: network methods → 17, guest-agent
/// methods → 18, other VM operations → 24.
fn vm_exit_policy(method: &str) -> ExitPolicy {
    let remote = if method.starts_with("net.") {
        EXIT_NETWORK
    } else if is_guest_method(method) {
        EXIT_GUEST
    } else {
        EXIT_OPERATION
    };
    ExitPolicy::domain(EXIT_SUPERVISOR, remote, "VM operation failed")
}

fn vm_failure(method: &str, error: RpcError) -> Failure {
    let mut failure = error.into_failure(&vm_exit_policy(method));
    if failure.message == "Method not found" && is_guest_method(method) {
        failure.message = format!(
            "helper does not support {method}; restart the VM \
                 (`vzctl vm stop <id> && vzctl vm start <id>`) after upgrading vz-helper"
        );
    }
    failure
}
