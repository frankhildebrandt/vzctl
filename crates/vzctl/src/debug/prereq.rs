use crate::config::DataSourcesConfig;
use crate::debug::sources::{configured_types, LoadedStack};
use crate::exit::{EXIT_DEBUG, EXIT_SUPERVISOR};
use crate::failure::Failure;
use crate::vm::ExecOutcome;
use serde_json::{json, Value};
use std::path::Path;
use std::time::Instant;

/// Checks each configured source type for its client binary in the via VM.
/// Returns whether all checks passed, and the checks.
pub(crate) fn doctor_checks(stack: &LoadedStack, socket_path: &Path) -> (bool, Vec<Value>) {
    let mut checks = Vec::new();
    let mut ok = true;
    for (source_type, via_key) in
        configured_types(&stack.environment.spec.observability.data_sources)
    {
        let vm_id = crate::vm_create::runtime_vm_id(&stack.environment.spec.project, via_key);
        let tool = source_type.tool_binary();
        let which = crate::vm::exec_in_vm(
            &vm_id,
            &["which".into(), tool.into()],
            None,
            &Default::default(),
            10_000,
            socket_path,
        );
        match which {
            Ok(outcome) if outcome.exit == 0 => {
                checks.push(json!({
                    "type": source_type.as_str(),
                    "status": "ok",
                    "via": via_key,
                    "vmId": vm_id,
                    "tool": tool,
                    "path": outcome.stdout.trim(),
                }));
            }
            Ok(outcome) => {
                ok = false;
                checks.push(json!({
                    "type": source_type.as_str(),
                    "status": "fail",
                    "via": via_key,
                    "vmId": vm_id,
                    "tool": tool,
                    "message": format!("{} not found in via VM PATH", tool),
                    "stderr": outcome.stderr.trim(),
                }));
            }
            Err(message) => {
                ok = false;
                checks.push(json!({
                    "type": source_type.as_str(),
                    "status": "fail",
                    "via": via_key,
                    "vmId": vm_id,
                    "tool": tool,
                    "message": message,
                }));
            }
        }
    }
    (ok, checks)
}

/// Runs a client in the via VM. Everything but an unreachable supervisor is a
/// data source failure.
pub(crate) fn exec_with_timing(
    vm_id: &str,
    cmd: &[String],
    env: &std::collections::BTreeMap<String, String>,
    timeout_ms: u64,
    socket_path: &Path,
) -> Result<(ExecOutcome, u64), Failure> {
    let started = Instant::now();
    let outcome = crate::vm::guest_exec(vm_id, cmd, None, env, timeout_ms, socket_path).map_err(
        |failure| match failure.code {
            EXIT_SUPERVISOR => failure,
            _ => Failure::new(EXIT_DEBUG, failure.message),
        },
    )?;
    Ok((outcome, started.elapsed().as_millis() as u64))
}

pub(crate) fn exec_json(outcome: &ExecOutcome, duration_ms: u64) -> Value {
    json!({
        "exit": outcome.exit,
        "stdout": outcome.stdout,
        "stderr": outcome.stderr,
        "truncated": outcome.truncated,
        "durationMs": duration_ms,
    })
}

pub(crate) fn ensure_data_sources(config: &DataSourcesConfig) -> Result<(), String> {
    if config.is_empty() {
        Err("observability.dataSources is empty; configure postgres, mysql, or nats sources".into())
    } else {
        Ok(())
    }
}
