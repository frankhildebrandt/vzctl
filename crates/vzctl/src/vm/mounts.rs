use super::*;

pub(super) fn guest_mount_unsupported(failure: &Failure) -> bool {
    let message = failure.message.to_ascii_lowercase();
    message.contains("unsupported") && message.contains("method")
}

/// Older helpers may apply the share but return an unsupported fs.mount
/// method. The installed bind helper enters PID 1's mount namespace itself.
fn guest_virtiofs_bind_mount(
    id: &str,
    mount: &crate::mounts::ResolvedMount,
    socket_path: &Path,
) -> Result<(), Failure> {
    let mut args = vec![
        "sudo".into(),
        "-n".into(),
        "/usr/local/lib/vzctl/virtiofs-bind".into(),
        "mount".into(),
        mount.name.clone(),
        mount.target.clone(),
    ];
    if mount.read_only {
        args.push("ro".into());
    }
    let result = exec_vm(id, &args, None, &BTreeMap::new(), 60_000, socket_path)?;
    let exit = result["exit_code"].as_u64().unwrap_or(1);
    if exit != 0 {
        let stderr = result
            .pointer("/exec/stderr")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        let stdout = result
            .pointer("/exec/stdout")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        let detail = if !stderr.is_empty() {
            stderr
        } else if !stdout.is_empty() {
            stdout
        } else {
            "virtiofs-bind failed"
        };
        return Err(Failure::new(
            EXIT_GUEST,
            format!("guest virtiofs bind {}: {detail}", mount.target),
        ));
    }
    Ok(())
}

pub(super) fn mount_vm(
    id: &str,
    source: &Path,
    target: &str,
    name: Option<&str>,
    read_only: bool,
    socket_path: &Path,
) -> Result<Value, Failure> {
    let _mutation = lock_bundle(id)?;
    let bundle = bundle_path(id);
    let _ = read_manifest(&bundle)?;
    let mut flag = format!("source={},target={}", source.display(), target);
    if let Some(name) = name {
        flag = format!("tag={name},{flag}");
    }
    if read_only {
        flag.push_str(",ro");
    }
    let mount = crate::mounts::parse_mount_flag(&flag)
        .map_err(|message| Failure::new(EXIT_INVALID_INPUT, message))?;
    let mut mounts = crate::mounts::read_manifest_mounts(&bundle)
        .map_err(|message| Failure::new(EXIT_VM_DISK, message))?;
    if mounts
        .iter()
        .any(|existing| existing.name == mount.name && existing.target != mount.target)
    {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!(
                "mount name {} already maps to {}",
                mount.name,
                mounts
                    .iter()
                    .find(|existing| existing.name == mount.name)
                    .map(|existing| existing.target.as_str())
                    .unwrap_or("?")
            ),
        ));
    }
    if mounts
        .iter()
        .any(|existing| existing.target == mount.target && existing.name != mount.name)
    {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!("mount target {} is already in use", mount.target),
        ));
    }
    mounts.retain(|existing| existing.name != mount.name);
    mounts.push(mount.clone());
    crate::mounts::write_manifest_mounts(&bundle, &mounts)
        .map_err(|message| Failure::new(EXIT_VM_DISK, message))?;

    if helper_is_running(id, socket_path)? {
        let rpc_result = rpc(
            socket_path,
            "vm.mount.add",
            json!({
                "vm_id": id,
                "name": mount.name,
                "source": mount.source,
                "target": mount.target,
                "read_only": mount.read_only,
            }),
        );
        let result = match rpc_result {
            Ok(value) => value,
            Err(failure) if guest_mount_unsupported(&failure) => {
                guest_virtiofs_bind_mount(id, &mount, socket_path)?;
                json!({ "mounts": mounts.iter().map(crate::mounts::ResolvedMount::to_json).collect::<Vec<_>>() })
            }
            Err(failure) => return Err(failure),
        };
        return Ok(json!({
            "apiVersion": API_VERSION,
            "command": "vm.mount",
            "status": "ok",
            "exit_code": 0,
            "summary": {
                "message": "mount added (live)",
                "vm_id": id,
                "live": true,
            },
            "vm_id": id,
            "mount": mount.to_json(),
            "mounts": result.get("mounts").cloned().unwrap_or(json!([])),
            "live": true,
        }));
    }
    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.mount",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": "mount recorded (VM stopped; applied on next start)",
            "vm_id": id,
            "live": false,
        },
        "vm_id": id,
        "mount": mount.to_json(),
        "mounts": mounts.iter().map(crate::mounts::ResolvedMount::to_json).collect::<Vec<_>>(),
        "live": false,
    }))
}

pub(super) fn unmount_vm(
    id: &str,
    target: Option<&str>,
    name: Option<&str>,
    socket_path: &Path,
) -> Result<Value, Failure> {
    let _mutation = lock_bundle(id)?;
    let bundle = bundle_path(id);
    let _ = read_manifest(&bundle)?;
    let mut mounts = crate::mounts::read_manifest_mounts(&bundle)
        .map_err(|message| Failure::new(EXIT_VM_DISK, message))?;
    let before = mounts.len();
    mounts.retain(|mount| {
        if let Some(name) = name {
            if mount.name == name {
                return false;
            }
        }
        if let Some(target) = target {
            if mount.target == target {
                return false;
            }
        }
        true
    });
    if mounts.len() == before {
        return Err(Failure::new(EXIT_INVALID_INPUT, "mount not found"));
    }
    crate::mounts::write_manifest_mounts(&bundle, &mounts)
        .map_err(|message| Failure::new(EXIT_VM_DISK, message))?;

    if helper_is_running(id, socket_path)? {
        let mut params = json!({ "vm_id": id });
        if let Some(name) = name {
            params["name"] = json!(name);
        }
        if let Some(target) = target {
            params["target"] = json!(target);
        }
        let result = rpc(socket_path, "vm.mount.remove", params)?;
        return Ok(json!({
            "apiVersion": API_VERSION,
            "command": "vm.unmount",
            "status": "ok",
            "exit_code": 0,
            "summary": {
                "message": "mount removed (live)",
                "vm_id": id,
                "live": true,
            },
            "vm_id": id,
            "mounts": result.get("mounts").cloned().unwrap_or(json!([])),
            "live": true,
        }));
    }
    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.unmount",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": "mount removed from manifest",
            "vm_id": id,
            "live": false,
        },
        "vm_id": id,
        "mounts": mounts.iter().map(crate::mounts::ResolvedMount::to_json).collect::<Vec<_>>(),
        "live": false,
    }))
}

pub(super) fn list_vm_mounts(id: &str, socket_path: &Path) -> Result<Value, Failure> {
    let bundle = bundle_path(id);
    let _ = read_manifest(&bundle)?;
    let mounts = crate::mounts::read_manifest_mounts(&bundle)
        .map_err(|message| Failure::new(EXIT_VM_DISK, message))?;
    let live = if helper_is_running(id, socket_path)? {
        rpc(socket_path, "vm.mount.list", json!({ "vm_id": id })).ok()
    } else {
        None
    };
    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.mounts",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": format!("{} mount(s)", mounts.len()),
            "vm_id": id,
        },
        "vm_id": id,
        "mounts": mounts.iter().map(crate::mounts::ResolvedMount::to_json).collect::<Vec<_>>(),
        "runtime": live,
    }))
}
