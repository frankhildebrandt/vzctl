//! Changed mounts reach an existing VM without costing its disk.
use super::drift::with_state_dir;
use super::*;

const VM: &str = "kube-lab/kube-server";

fn vm(mounts: Value) -> Resource {
    let spec = json!({"from": "base", "mounts": mounts}).to_string();
    resource("vm", VM, &spec, "running")
}

/// Commands that bring a VM whose last run recorded `src` at `/srv` in line
/// with `wanted`, in a stack directory `{stack}` holding the volume.
fn commands(mode: Mode, wanted: Value) -> Vec<String> {
    let stack = tempfile::tempdir().unwrap();
    let volume = stack.path().join("src");
    fs::create_dir(&volume).unwrap();
    let volume = volume.canonicalize().unwrap();
    let mut environment = scoped_network_environment();
    environment.spec.vms.retain(|name, _| name == "kube-server");
    environment.spec.volumes.insert("src".into(), "src".into());
    let config = environment.spec.vms.get_mut("kube-server").unwrap();
    config.mounts = serde_json::from_value(wanted.clone()).unwrap();
    let recorded = vm(json!([{"source": "src", "target": "/srv", "readOnly": false}]));
    let plan = build_plan(mode, vec![vm(wanted)], vec![recorded]);
    assert!(plan.actions.iter().all(|action| !action.breaking));

    let mut commands = Vec::new();
    with_state_dir(|state| {
        let bundle = state.join("vms").join(VM);
        fs::create_dir_all(&bundle).unwrap();
        let manifest = json!({"mounts": [
            {"name": "src", "source": volume, "target": "/srv"},
            {"name": "manual", "source": "/Users", "target": "/manual"},
        ]});
        fs::write(bundle.join("vm.json"), manifest.to_string()).unwrap();
        let config = stack.path().join("hypernetwork.config.yaml");
        update_declared_mounts(&environment, &plan, &config, &mut |args| {
            let command = args.join(" ");
            commands.push(command.replace(&*volume.to_string_lossy(), "{src}"));
            Ok(Value::Null)
        })
        .unwrap();
    });
    commands
}

#[test]
fn apply_moves_changes_and_removes_a_declared_mount() {
    let unmount = format!("vm unmount {VM} --target /srv");
    let mount = format!("vm mount {VM} --source {{src}} --target");
    assert_eq!(commands(Mode::Apply, json!([])), [unmount.as_str()]);
    assert_eq!(
        commands(Mode::Apply, json!([{"source": "src", "target": "/app"}])),
        [unmount.clone(), format!("{mount} /app --tag src")]
    );
    assert_eq!(
        commands(
            Mode::Apply,
            json!([{"source": "src", "target": "/srv", "readOnly": true}])
        ),
        [unmount, format!("{mount} /srv --tag src --ro")]
    );
}

#[test]
fn unchanged_mounts_and_up_run_no_command() {
    let unchanged = json!([{"source": "src", "target": "/srv", "readOnly": false}]);
    assert!(commands(Mode::Apply, unchanged).is_empty());
    assert!(commands(Mode::Up, json!([])).is_empty());
    let (old, new) = (
        vm(json!([{"source": "src", "target": "/srv"}])),
        vm(json!([])),
    );
    let notice = unapplied_vm_changes(&[new], &[old]).unwrap();
    assert!(notice.contains("mounts changed"), "{notice}");
}
