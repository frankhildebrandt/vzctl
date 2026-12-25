//! Declared volume mounts. They live in `vm.json` and can change while the VM
//! runs, so a changed mount never costs the VM or its disk.
use super::*;
use crate::mounts::ResolvedMount;

/// Mounts the config declares for a VM, with checked absolute host paths.
pub(super) fn declared_mounts(
    environment: &Environment,
    name: &str,
    config_dir: &Path,
) -> Result<Vec<ResolvedMount>, Failure> {
    let invalid = |source: &str, detail: String| {
        let message = format!("VM {name} mount source {source:?}{detail}");
        Failure::new(EXIT_INVALID_INPUT, message)
    };
    environment.spec.vms[name]
        .mounts
        .iter()
        .map(|mount| {
            let Some(path) = environment.spec.volumes.get(&mount.source) else {
                return Err(invalid(&mount.source, " is unknown".into()));
            };
            let source = config::checked_volume_path(path, config_dir)
                .map_err(|message| invalid(&mount.source, format!(": {message}")))?;
            Ok(ResolvedMount {
                name: mount.source.clone(),
                source,
                target: mount.target.clone(),
                read_only: mount.read_only,
            })
        })
        .collect()
}

/// Brings the mounts of kept VMs with a planned change in line with the config,
/// including VMs that return to a disk kept on this Mac.
/// `up` plans no changes and therefore leaves them alone.
pub(super) fn update_declared_mounts(
    environment: &Environment,
    plan: &Plan,
    config_path: &Path,
    run: &mut dyn FnMut(&[&str]) -> Result<Value, Failure>,
) -> Result<(), Failure> {
    let config_dir = config::config_dir(config_path);
    for name in environment.spec.vms.keys() {
        let runtime_id = vm_runtime_id(environment, name);
        let Some(recorded) = recorded_mounts_of_changed_vm(plan, &runtime_id) else {
            continue;
        };
        let wanted = declared_mounts(environment, name, &config_dir)?;
        let bundle = crate::state_dir().join("vms").join(&runtime_id);
        let present = crate::mounts::read_manifest_mounts(&bundle)
            .map_err(|message| Failure::new(EXIT_OPERATION, message))?;
        for mount in outdated(&present, &recorded, &wanted) {
            run(&["vm", "unmount", &runtime_id, "--target", &mount.target])?;
        }
        for mount in &wanted {
            let source = mount.source.to_string_lossy();
            let mut args = vec!["vm", "mount", &runtime_id, "--source", &source];
            args.extend(["--target", &mount.target, "--tag", &mount.name]);
            if mount.read_only {
                args.push("--ro");
            }
            run(&args)?;
        }
    }
    Ok(())
}

/// Mounts the last run recorded for a VM this run changes; `None` for the rest.
fn recorded_mounts_of_changed_vm(plan: &Plan, vm_id: &str) -> Option<Vec<config::VmMount>> {
    plan.actions
        .iter()
        .find(|action| action.name == vm_id && (action.changes_vm() || action.brings_vm_here()))?;
    let recorded = plan
        .actual
        .iter()
        .find(|resource| resource.kind == "vm" && resource.name == vm_id)
        .and_then(|resource| recorded_spec(resource).get("mounts").cloned())
        .and_then(|mounts| serde_json::from_value(mounts).ok());
    Some(recorded.unwrap_or_default())
}

/// Mounts of the VM that came from the config and differ from it now. Mounts
/// added with `vzctl vm mount` are not recorded and stay.
fn outdated<'a>(
    present: &'a [ResolvedMount],
    recorded: &[config::VmMount],
    wanted: &[ResolvedMount],
) -> Vec<&'a ResolvedMount> {
    present
        .iter()
        .filter(|mount| {
            !wanted.contains(mount)
                && recorded
                    .iter()
                    .any(|old| old.source == mount.name && old.target == mount.target)
        })
        .collect()
}
