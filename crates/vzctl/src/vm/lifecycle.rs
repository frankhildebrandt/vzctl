use super::*;
use crate::storage::Storage;
use std::os::unix::fs::OpenOptionsExt;

/// Held bundle locks. Dropping them unlocks explicitly: a process forked in
/// parallel shares the descriptors until it execs and would keep them locked.
pub(crate) struct BundleLock(Vec<std::fs::File>);

#[cfg(test)]
impl BundleLock {
    /// Descriptors as a process forked right now would inherit them.
    pub(super) fn duplicates(&self) -> Vec<std::fs::File> {
        self.0
            .iter()
            .map(|file| file.try_clone().unwrap())
            .collect()
    }
}

impl Drop for BundleLock {
    fn drop(&mut self) {
        for file in &self.0 {
            let _ = file.unlock();
        }
    }
}

/// Keep the same persistent flock as the supervisor across bundle mutations.
/// Nested VMs share their namespace lock and exclusively lock their own VM.
pub(crate) fn lock_bundle(id: &str) -> Result<BundleLock, Failure> {
    if !crate::vm_create::valid_vm_id(id) {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!("invalid VM ID: {id}"),
        ));
    }
    let dir = crate::state_dir().join("vm-locks");
    let acquire = |name: &str, shared: bool| -> std::io::Result<std::fs::File> {
        fs::create_dir_all(&dir)?;
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(dir.join(format!("{name}.lock")))?;
        if shared {
            file.try_lock_shared()?;
        } else {
            file.try_lock()?;
        }
        Ok(file)
    };
    let failure =
        |error| Failure::new(EXIT_VM_DISK, format!("cannot lock VM bundle {id}: {error}"));
    let mut locks = BundleLock(Vec::new());
    if let Some((project, _)) = id.split_once('/') {
        locks.0.push(acquire(project, true).map_err(failure)?);
    }
    locks
        .0
        .push(acquire(&id.replace('/', "%2F"), false).map_err(failure)?);
    Ok(locks)
}

pub(crate) fn start_vm(id: &str, socket_path: &Path) -> Result<Value, Failure> {
    let bundle = bundle_path(id);
    let manifest = read_manifest(&bundle)?;
    Storage::open(&crate::state_dir()).require_disks(id)?;
    let result = rpc(
        socket_path,
        "vm.start",
        json!({ "vm_id": id, "bundle": bundle }),
    )?;
    let state = result["state"].as_str().unwrap_or("starting");
    let pid = result.get("pid").cloned().unwrap_or(Value::Null);
    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.start",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": format!("VM {id} {state}"),
            "vm_id": id,
            "state": state,
        },
        "vm": {
            "id": id,
            "state": state,
            "pid": pid,
            "bundle": bundle,
            "managed-by": manifest.get("managed-by").cloned().unwrap_or(Value::Null),
            "roles": manifest.get("roles").cloned().unwrap_or_else(|| json!([])),
        },
    }))
}

pub(super) fn open_display(id: &str, socket_path: &Path) -> Result<Value, Failure> {
    let display = rpc(socket_path, "vm.display.open", json!({ "vm_id": id }))?;
    if display["opened"] != true || display["vm_id"] != id {
        return Err(Failure::new(
            EXIT_OPERATION,
            format!("helper did not confirm opening the display for {id}"),
        ));
    }
    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.display",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": format!("Opened display for {id}"),
            "vm_id": id,
        },
        "display": display,
    }))
}

pub(crate) fn stop_vm(id: &str, wait: bool, socket_path: &Path) -> Result<Value, Failure> {
    rpc(socket_path, "vm.stop", json!({ "vm_id": id }))?;
    if wait {
        wait_stopped(id, socket_path)?;
    }
    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.stop",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": format!("VM {id} stopped"),
            "vm_id": id,
            "state": "stopped",
        },
        "vm": {
            "id": id,
            "state": "stopped",
        },
    }))
}

pub(super) fn restart_vm(id: &str, socket_path: &Path) -> Result<Value, Failure> {
    stop_vm(id, true, socket_path)?;
    let mut envelope = start_vm(id, socket_path)?;
    envelope["command"] = json!("vm.restart");
    if let Some(summary) = envelope.get_mut("summary").and_then(Value::as_object_mut) {
        let state = summary
            .get("state")
            .and_then(Value::as_str)
            .unwrap_or("starting");
        summary.insert(
            "message".into(),
            json!(format!("VM {id} restarted ({state})")),
        );
    }
    Ok(envelope)
}

/// Shared by a single delete and stack purge. Mutators check again under
/// the same bundle lock used by create and by the supervisor's vm.start.
pub(crate) fn verify_delete_manifest(
    id: &str,
    manifest: &Value,
    expected_instance_id: Option<&str>,
) -> Result<(), Failure> {
    if expected_instance_id
        .is_some_and(|expected| manifest["identity"]["instance_id"].as_str() != Some(expected))
        || manifest.get("vm_id").is_some_and(|vm_id| vm_id != id)
    {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!("VM instance for {id} changed or cannot be verified; refusing to delete"),
        ));
    }
    if manifest["managed-by"] != "vzctl" {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!(
                "refusing to delete unmanaged VM bundle {}",
                bundle_path(id).display()
            ),
        ));
    }
    Ok(())
}

pub(super) fn delete_vm(
    id: &str,
    force: bool,
    expected_instance_id: Option<&str>,
    socket_path: &Path,
) -> Result<Value, Failure> {
    let _mutation = lock_bundle(id)?;
    let bundle = bundle_path(id);
    let manifest = match read_manifest(&bundle) {
        Ok(manifest) => Some(manifest),
        // A missing *manifest* can also mean this path is a project directory
        // containing several VMs. Only a missing path is a runtime-only orphan.
        Err(failure)
            if force
                && expected_instance_id.is_none()
                && failure.code == EXIT_INVALID_INPUT
                && fs::symlink_metadata(&bundle)
                    .is_err_and(|error| error.kind() == std::io::ErrorKind::NotFound) =>
        {
            None
        }
        Err(failure) => return Err(failure),
    };
    if let Some(manifest) = &manifest {
        verify_delete_manifest(id, manifest, expected_instance_id)?;
    }

    let storage = Storage::open(&crate::state_dir());
    if !force {
        storage.require_disks(id)?;
    }

    // Prefer supervisor purge (clears helper bookkeeping + SQLite attachments/ports).
    // Fall back to stop + detach when purge is unavailable (older supervisor).
    let mut detached = Vec::new();
    let mut ports_removed = 0u64;
    let mut purged_runtime = false;
    let purge_result = rpc(socket_path, "vm.purge", json!({ "vm_id": id }));
    match purge_result {
        Ok(result) => {
            purged_runtime = true;
            if let Some(networks) = result["detached_networks"].as_array() {
                for network in networks {
                    if let Some(name) = network.as_str() {
                        detached.push(name.to_string());
                    }
                }
            }
            ports_removed = result["ports_removed"].as_u64().unwrap_or(0);
        }
        Err(failure)
            if force
                || failure.message.contains("Method not found")
                || failure.message.contains("vm.purge") =>
        {
            match rpc(socket_path, "vm.stop", json!({ "vm_id": id })) {
                Ok(_) => {}
                Err(_) if force => {}
                Err(stop_failure) => return Err(stop_failure),
            }
            match wait_stopped(id, socket_path) {
                Ok(()) => {}
                Err(_) if force => {}
                Err(wait_failure) => return Err(wait_failure),
            }
            match rpc(socket_path, "net.list", json!({})) {
                Ok(snapshot) => {
                    for attachment in snapshot["attachments"].as_array().into_iter().flatten() {
                        if attachment["vm_id"] == id {
                            let network = attachment
                                .get("network_id")
                                .unwrap_or(&attachment["network"])
                                .as_str()
                                .unwrap_or_default()
                                .to_string();
                            match rpc(
                                socket_path,
                                "net.detach",
                                json!({ "vm_id": id, "network": network, "project": attachment["project"] }),
                            ) {
                                Ok(_) => detached.push(network),
                                Err(_) if force => {}
                                Err(detach_failure) => {
                                    return Err(map_network_failure(detach_failure))
                                }
                            }
                        }
                    }
                }
                Err(_) if force => {}
                Err(list_failure) => return Err(map_network_failure(list_failure)),
            }
        }
        Err(failure) => return Err(failure),
    }

    let mut abandoned = Vec::new();
    let purged = if manifest.is_some() && bundle.is_dir() {
        abandoned = storage.remove_bundle(&bundle, force)?;
        for disk in &abandoned {
            eprintln!(
                "volume is not connected; disk of {id} stays at {}",
                disk.display()
            );
        }
        true
    } else {
        manifest.is_some()
    };

    let message = if purged {
        format!("VM {id} deleted")
    } else {
        format!("VM {id} cleaned up (no bundle; runtime/DB purged)")
    };

    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.delete",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": message,
            "vm_id": id,
            "deleted": true,
            "purged_bundle": purged,
            "purged_runtime": purged_runtime,
            "detached": detached.len(),
            "ports_removed": ports_removed,
        },
        "vm": {
            "id": id,
            "deleted": true,
            "bundle": bundle,
            "purged_bundle": purged,
            "abandoned_disks": abandoned,
            "purged_runtime": purged_runtime,
            "detached_networks": detached,
            "ports_removed": ports_removed,
        },
    }))
}

pub(super) fn map_network_failure(failure: Failure) -> Failure {
    if failure.code == EXIT_OPERATION {
        Failure::new(EXIT_NETWORK, failure.message)
    } else {
        failure
    }
}

pub(super) fn agent_upgrade_vm(
    all: bool,
    id: Option<&str>,
    socket_path: &Path,
) -> Result<Value, Failure> {
    let targets = if all {
        let records = rpc(socket_path, "vm.list", json!({}))?;
        records
            .as_array()
            .into_iter()
            .flatten()
            .filter(|record| record["state"].as_str() == Some("running"))
            .filter_map(|record| {
                record["vm_id"]
                    .as_str()
                    .or_else(|| record["id"].as_str())
                    .map(str::to_string)
            })
            .collect::<Vec<_>>()
    } else {
        vec![id.unwrap_or_default().to_string()]
    };
    if targets.is_empty() {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            "no running VMs selected for guest utils upgrade",
        ));
    }
    let bundle = crate::guest_utils::ensure_cached_bundle(&crate::state_dir())
        .map_err(|error| Failure::new(EXIT_UNAVAILABLE, error.message))?;
    let results = crate::guest_utils::rollout_targets(&targets, &bundle, &mut |method, params| {
        rpc(socket_path, method, params).map_err(|failure| failure.message)
    })
    .map_err(|error| Failure::new(EXIT_GUEST, error.message))?;
    let upgraded = results
        .iter()
        .filter(|result| result["status"].as_str() == Some("upgraded"))
        .count();
    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.agent.upgrade",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": if upgraded > 0 {
                format!("guest utils upgraded on {upgraded} VM(s)")
            } else {
                "guest utils already current".to_string()
            },
            "bundle_id": bundle.bundle_id,
            "agent_version": bundle.agent_version,
            "upgraded": upgraded,
            "total": results.len(),
        },
        "results": results,
    }))
}

pub(super) fn wait_stopped(vm_id: &str, socket_path: &Path) -> Result<(), Failure> {
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let records = rpc(socket_path, "vm.list", json!({}))?;
        let active = records.as_array().into_iter().flatten().any(|record| {
            record["vm_id"] == vm_id
                && matches!(record["state"].as_str(), Some("starting" | "running"))
        });
        if !active {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err(Failure::new(
                EXIT_OPERATION,
                format!("VM {vm_id} did not stop before timeout"),
            ));
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}
