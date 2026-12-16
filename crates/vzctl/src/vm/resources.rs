use super::*;

/// A graphics-only stack change must never restart the guest or replace its disk.
pub(crate) fn sync_graphics(id: &str, enabled: bool) -> Result<bool, Failure> {
    let _mutation = lock_bundle(id)?;
    let bundle = bundle_path(id);
    let mut manifest = read_manifest(&bundle)?;
    if manifest["resources"]["graphics"].as_bool().unwrap_or(false) == enabled {
        return Ok(false);
    }
    if manifest["managed-by"] != "vzctl" {
        return Err(Failure::new(
            EXIT_OPERATION,
            format!("refusing to change unmanaged VM {id}"),
        ));
    }
    patch_resources(&bundle, &mut manifest, None, None, Some(enabled))?;
    Ok(true)
}

pub(crate) fn modify_vm(
    id: &str,
    cpus: Option<u32>,
    memory_mib: Option<u64>,
    graphics: Option<bool>,
    socket_path: &Path,
) -> Result<Value, Failure> {
    let _mutation = lock_bundle(id)?;
    let bundle = bundle_path(id);
    let mut manifest = read_manifest(&bundle)?;
    patch_resources(&bundle, &mut manifest, cpus, memory_mib, graphics)?;
    let restart_required = helper_is_running(id, socket_path)?;
    let message = if restart_required {
        "resources updated (restart required)"
    } else {
        "resources updated (applied on next start)"
    };
    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.modify",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": message,
            "vm_id": id,
            "live": false,
            "restart_required": restart_required,
        },
        "vm": {
            "id": id,
            "bundle": bundle,
            "resources": manifest["resources"],
        },
        "live": false,
        "restart_required": restart_required,
    }))
}

/// Patch only the requested fields while holding the bundle lock.
fn patch_resources(
    bundle: &Path,
    manifest: &mut Value,
    cpus: Option<u32>,
    memory_mib: Option<u64>,
    graphics: Option<bool>,
) -> Result<(), Failure> {
    let root = manifest
        .as_object_mut()
        .ok_or_else(|| Failure::new(EXIT_VM_DISK, "VM manifest is not an object"))?;
    let resources = root.entry("resources".to_string()).or_insert_with(
        || json!({ "cpus": crate::DEFAULT_VM_CPUS, "memory_mib": crate::DEFAULT_VM_MEMORY_MIB }),
    );
    let resources_obj = resources
        .as_object_mut()
        .ok_or_else(|| Failure::new(EXIT_VM_DISK, "VM manifest resources is not an object"))?;
    if let Some(cpus) = cpus {
        resources_obj.insert("cpus".to_string(), json!(cpus));
    }
    if let Some(memory_mib) = memory_mib {
        resources_obj.insert("memory_mib".to_string(), json!(memory_mib));
    }
    if let Some(graphics) = graphics {
        resources_obj.insert("graphics".to_string(), json!(graphics));
    }
    let pretty = serde_json::to_string_pretty(manifest).map_err(|error| {
        Failure::new(
            EXIT_VM_DISK,
            format!("cannot serialize VM manifest: {error}"),
        )
    })?;
    let path = bundle.join("vm.json");
    crate::config::write_durable(&path, format!("{pretty}\n").as_bytes())
        .map_err(|error| Failure::new(EXIT_VM_DISK, error))
}
