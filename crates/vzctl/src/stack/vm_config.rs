//! Read the editable VM fields and apply an optimistic, project-bound edit
//! using the same lock, validation and lossless writer as `stack vm add`.
use super::*;
use crate::config::{split_runtime_vm_id, validate_path, Environment, VmConfig};
use serde::Deserialize;
use sha2::{Digest, Sha256};

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "camelCase", deny_unknown_fields)]
enum Edit {
    Create {
        from: String,
        disk: String,
        cpus: u32,
        memory: String,
        #[serde(default)]
        graphics: bool,
        network: Option<String>,
        roles: Vec<String>,
    },
    Resources {
        revision: String,
        cpus: u32,
        memory: String,
        graphics: Option<bool>,
    },
    Replace {
        revision: String,
        from: String,
        disk: String,
        cpus: u32,
        memory: String,
        graphics: Option<bool>,
    },
    Delete {
        revision: String,
    },
    Mount {
        revision: String,
        source: String,
        target: String,
        #[serde(rename = "readOnly")]
        read_only: bool,
    },
    Unmount {
        revision: String,
        target: String,
    },
}

fn revision(vm: &VmConfig) -> String {
    hex::encode(Sha256::digest(
        serde_json::to_vec(vm).expect("VM serializes"),
    ))
}

fn projection(env: &Environment, path: &Path) -> Result<Value, Vec<ValidationIssue>> {
    let vms: serde_json::Map<_, _> = env
        .spec
        .vms
        .iter()
        .map(|(key, vm)| {
            let fields = json!({
                "revision": revision(vm),
                "from": vm.from,
                "disk": vm.disk,
                "cpus": vm.cpus,
                "memory": vm.memory,
                "graphics": vm.graphics,
                "mounts": vm.mounts
            });
            (key.clone(), fields)
        })
        .collect();
    // Single-NIC creation can only select vmnet. Docker bridges need their
    // unique Docker/router owner and an additional vmnet NIC.
    let networks: Vec<_> = env
        .spec
        .networks
        .iter()
        .filter(|(_, network)| network.backend == NetworkBackend::Vmnet)
        .map(|(key, _)| key)
        .collect();
    let mut volumes = serde_json::Map::new();
    let directory = path.parent().unwrap_or(Path::new("."));
    for (name, source) in &env.spec.volumes {
        let resolved = crate::config::checked_volume_path(source, directory)
            .map_err(|error| vec![ValidationIssue::new("$.spec.volumes", error, "semantic")])?;
        volumes.insert(name.clone(), json!(resolved));
    }
    Ok(json!({
        "project": env.spec.project,
        "vms": vms,
        "images": env.spec.images.keys().collect::<Vec<_>>(),
        "networks": networks,
        "declaredNetworks": env.spec.networks.keys().collect::<Vec<_>>(),
        "volumes": volumes
    }))
}

fn invalid(message: &str) -> Vec<ValidationIssue> {
    vec![ValidationIssue::new("$.spec.vms", message, "semantic")]
}

fn apply(env: &mut Environment, id: &str, edit: Edit) -> Result<(), Vec<ValidationIssue>> {
    let (project, name) = split_runtime_vm_id(id).ok_or_else(|| invalid("expected project/vm"))?;
    if env.spec.project != project {
        return Err(invalid("VM does not belong to this project"));
    }
    let expected = match &edit {
        Edit::Create { .. } => None,
        Edit::Resources { revision, .. }
        | Edit::Replace { revision, .. }
        | Edit::Delete { revision }
        | Edit::Mount { revision, .. }
        | Edit::Unmount { revision, .. } => Some(revision),
    };
    if let Some(expected) = expected {
        let vm = env
            .spec
            .vms
            .get(&name)
            .ok_or_else(|| invalid("VM declaration no longer exists"))?;
        if revision(vm) != *expected {
            return Err(invalid("VM declaration changed; reopen the editor"));
        }
    }
    match edit {
        Edit::Create {
            from,
            disk,
            cpus,
            memory,
            graphics,
            roles,
            network,
        } => add_vm(
            env,
            &name,
            &AddVmOptions {
                from_image: from,
                disk,
                cpus: Some(cpus),
                memory: Some(memory),
                graphics,
                network,
                ip: None,
                roles,
                cloud_init: None,
                host: None,
            },
        ),
        Edit::Resources {
            cpus,
            memory,
            graphics,
            ..
        } => {
            let vm = env.spec.vms.get_mut(&name).expect("revision checked");
            // The editor fills absent values with runtime defaults. Keep them
            // implicit when toggling graphics so this stays an in-place edit.
            if vm.cpus.is_some() || cpus != crate::DEFAULT_VM_CPUS {
                vm.cpus = Some(cpus);
            }
            if vm.memory.is_some()
                || crate::vm_create::parse_memory_mib(&memory) != Ok(crate::DEFAULT_VM_MEMORY_MIB)
            {
                vm.memory = Some(memory);
            }
            vm.graphics = graphics.unwrap_or(vm.graphics);
            Ok(())
        }
        Edit::Replace {
            from,
            disk,
            cpus,
            memory,
            graphics,
            ..
        } => {
            let vm = env.spec.vms.get_mut(&name).expect("revision checked");
            vm.from = from;
            vm.disk = disk;
            vm.cpus = Some(cpus);
            vm.memory = Some(memory);
            vm.graphics = graphics.unwrap_or(vm.graphics);
            Ok(())
        }
        Edit::Delete { .. } => remove_vm(env, &name),
        Edit::Mount {
            source,
            target,
            read_only,
            ..
        } => add_mount(env, &name, &source, &target, read_only),
        Edit::Unmount { target, .. } => remove_mount(env, &name, &target),
    }
}

pub(super) fn command(args: &[String], requested: Format, edit: bool) -> ExitCode {
    let command = if edit {
        "stack.vm.edit"
    } else {
        "stack.vm.config"
    };
    let options = parse_common_name(args, command).and_then(|(options, name)| {
        if edit != name.is_some() {
            return Err(Failure::new(
                EXIT_USAGE,
                "use stack vm config or stack vm edit <project/vm> (JSON on stdin)",
            ));
        }
        Ok((options, name))
    });
    let (options, id) = match options {
        Ok(options) => options,
        Err(failure) => {
            emit_failure(requested, command, &failure);
            return ExitCode::from(failure.code);
        }
    };
    let path = config_path(&options.config);
    let result = if let Some(id) = id {
        match serde_json::from_reader(std::io::stdin().lock()) {
            Ok(edit) => update_environment_file(&path, |env| apply(env, &id, edit)),
            Err(error) => Err(invalid(&format!("invalid VM edit: {error}"))),
        }
    } else {
        validate_path(&path)
    };
    let result = result.and_then(|env| Ok((projection(&env, &path)?, env.spec.project)));
    match result {
        Ok((payload, project)) => {
            let message = if edit {
                format!("updated {}", path.display())
            } else if matches!(options.format, Format::Json) {
                format!("VM declarations for {project}")
            } else {
                payload.to_string()
            };
            emit_success(options.format, command, payload, message);
            ExitCode::SUCCESS
        }
        Err(issues) => {
            emit_validation_failure(options.format, command, &path, &issues);
            ExitCode::from(EXIT_INVALID_INPUT)
        }
    }
}
