//! VM settings that only take effect while the VM is created: the base image,
//! the cloud-init seed and the declared mounts. Changing one of them means
//! deleting and creating the VM.
use super::*;

/// Label of `input` resources that name the VMs seeded from the file.
const CLOUD_INIT_OF: &str = "cloud_init_of";
/// `vm.json` field with the fingerprint of the settings the VM was created from.
const MANIFEST_FIELD: &str = "creation_fingerprint";

/// Create-only fields in which the wanted VM differs from the recorded one. A
/// field the recorded spec does not know comes from an older vzctl, whose VMs
/// must survive the upgrade, so it never counts as changed.
pub(super) fn changed_creation_fields(
    current: &Resource,
    wanted: &Resource,
    actual: &[Resource],
    desired: &[Resource],
) -> Vec<&'static str> {
    let (before, after) = (recorded_spec(current), recorded_spec(wanted));
    let differs = |field: &str| {
        before
            .get(field)
            .is_some_and(|value| comparable(field, value) != comparable(field, &after[field]))
    };
    ["from", "cloudInit", "mounts"]
        .into_iter()
        .filter(|field| {
            differs(field)
                || (*field == "cloudInit" && cloud_init_file_edited(&wanted.name, actual, desired))
        })
        .collect()
}

fn recorded_spec(resource: &Resource) -> Value {
    resource
        .labels
        .get("spec")
        .and_then(|spec| serde_json::from_str(spec).ok())
        .unwrap_or_default()
}

/// Mounts without regard to their order and to spelled-out defaults.
fn comparable(field: &str, value: &Value) -> Value {
    match serde_json::from_value::<Vec<config::VmMount>>(value.clone()) {
        Ok(mounts) if field == "mounts" => json!(sorted_mounts(&mounts)),
        _ => value.clone(),
    }
}

fn sorted_mounts(mounts: &[config::VmMount]) -> Vec<config::VmMount> {
    let mut mounts = mounts.to_vec();
    mounts.sort_by(|left, right| left.target.cmp(&right.target));
    mounts
}

/// Whether the content of the VM's cloud-init file differs from the recorded one.
fn cloud_init_file_edited(vm_id: &str, actual: &[Resource], desired: &[Resource]) -> bool {
    desired
        .iter()
        .filter(|resource| seeded_vms(resource).any(|seeded| seeded == vm_id))
        .any(|wanted| {
            actual.iter().any(|current| {
                current.kind == wanted.kind
                    && current.name == wanted.name
                    && current.labels.get("spec") != wanted.labels.get("spec")
            })
        })
}

fn seeded_vms(resource: &Resource) -> impl Iterator<Item = &str> {
    resource
        .labels
        .get(CLOUD_INIT_OF)
        .into_iter()
        .flat_map(|vms| vms.split(','))
}

/// True for the fingerprint of a cloud-init file, which only `apply` puts into effect.
pub(super) fn is_cloud_init_input(resource: &Resource) -> bool {
    resource.labels.contains_key(CLOUD_INIT_OF)
}

/// Label naming the VMs seeded from `path`; empty for any other input file.
pub(super) fn cloud_init_label(
    environment: &Environment,
    base: &Path,
    path: &Path,
) -> Option<(String, String)> {
    let vms = environment
        .spec
        .vms
        .iter()
        .filter(|(_, vm)| {
            vm.cloud_init
                .as_ref()
                .is_some_and(|file| base.join(file) == path)
        })
        .map(|(name, _)| vm_runtime_id(environment, name))
        .collect::<Vec<_>>();
    (!vms.is_empty()).then(|| (CLOUD_INIT_OF.to_string(), vms.join(",")))
}

/// Plan reason that says what changed and what a replacement costs.
pub(super) fn replacement_reason(fields: &[&str]) -> String {
    format!(
        "{} changed; it only takes effect at creation, so the VM is deleted and created again and its disk is lost",
        fields.join(", ")
    )
}

/// VM changes `up` leaves alone, as one sentence for its result; `None` without any.
pub(super) fn unapplied_vm_changes(desired: &[Resource], actual: &[Resource]) -> Option<String> {
    let changes = build_plan(Mode::Apply, desired.to_vec(), actual.to_vec())
        .actions
        .into_iter()
        .filter(PlanAction::replaces_vm)
        .map(|action| format!("{} ({})", action.name, action.reason))
        .collect::<Vec<_>>();
    (!changes.is_empty()).then(|| {
        format!(
            "changed VMs were not updated, use vzctl apply: {}",
            changes.join("; ")
        )
    })
}

/// Fingerprint of the create-only settings, including the cloud-init content.
pub(super) fn creation_fingerprint(vm: &VmConfig, config_dir: &Path) -> Result<String, Failure> {
    let seed = match &vm.cloud_init {
        Some(file) => file_fingerprint(&config_dir.join(file))?,
        None => None,
    };
    let settings = json!([vm.from, seed, sorted_mounts(&vm.mounts)]);
    Ok(hex::encode(Sha256::digest(settings.to_string())))
}

/// Whether the bundle was created from exactly these settings. Bundles of an
/// older vzctl carry no fingerprint and never match.
pub(super) fn created_from(bundle: &Path, fingerprint: &str) -> Result<bool, Failure> {
    let manifest = crate::vm::read_manifest(bundle)?;
    Ok(manifest[MANIFEST_FIELD] == fingerprint)
}

/// Remember in the bundle which settings the VM was created from.
pub(super) fn record_creation(vm_id: &str, fingerprint: &str) -> Result<(), Failure> {
    let _mutation = crate::vm::lock_bundle(vm_id)?;
    let bundle = crate::state_dir().join("vms").join(vm_id);
    let mut manifest = crate::vm::read_manifest(&bundle)?;
    manifest[MANIFEST_FIELD] = json!(fingerprint);
    let text = format!("{manifest:#}\n");
    config::write_durable(&bundle.join("vm.json"), text.as_bytes())
        .map_err(|error| Failure::new(EXIT_OPERATION, error))
}
