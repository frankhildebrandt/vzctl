use super::*;
use disks::Disk;

#[derive(Serialize)]
pub(super) struct Bundle {
    pub path: PathBuf,
    pub instance: String,
    manifest_hash: String,
    pub disks: Vec<Disk>,
}

impl Bundle {
    pub fn verify(&self, id: &str) -> Result<(), Failure> {
        let manifest = disks::bundle_manifest(&self.path, id)
            .ok()
            .flatten()
            .ok_or_else(changed)?;
        crate::vm::verify_delete_manifest(id, &manifest, Some(&self.instance))
            .map_err(|_| changed())?;
        let storage = Storage::read_only(&crate::state_dir());
        if self.manifest_hash != digest(&manifest)?
            || !self
                .path
                .join(KEPT_MARKER)
                .symlink_metadata()
                .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
            || self.disks
                != disks::inspect(&storage, &self.path, id, &manifest).map_err(|_| changed())?
        {
            return Err(changed());
        }
        Ok(())
    }
}

fn instance(manifest: &Value) -> Option<&str> {
    manifest["identity"]["instance_id"].as_str().filter(|id| {
        !id.is_empty()
            && !id.starts_with('-')
            && !id.contains(char::is_whitespace)
            && !id.contains(char::is_control)
    })
}

pub(super) fn owner_matches(labels: &Value, project: &str, stack: &str) -> bool {
    [
        ("project", project),
        ("stack", stack),
        ("stack_id", stack),
        ("managed-by", "vzctl"),
    ]
    .into_iter()
    .all(|(key, expected)| labels.get(key).is_none_or(|value| value == expected))
}

fn recorded_owner(vm: &Resource, env: &Environment) -> bool {
    let label = |key| vm.labels.get(key).map(String::as_str);
    label("managed-by") == Some("vzctl")
        && label("project") == Some(env.spec.project.as_str())
        && label("stack_id") == Some(stack_id(env).as_str())
        && label("stack").is_none_or(|value| value == stack_id(env))
}

fn helper_matches(vm: &Value, bundle: &Path, manifest: &Value) -> bool {
    let Some(path) = vm["bundle"].as_str() else {
        return false;
    };
    matches!(
        vm["state"].as_str(),
        Some("running" | "starting" | "stopped" | "failed")
    ) && fs::canonicalize(path).is_ok_and(|path| Some(path) == fs::canonicalize(bundle).ok())
        && vm
            .get("instance_id")
            .is_none_or(|id| id == &manifest["identity"]["instance_id"])
}

/// Include bundles left behind by an interrupted apply and other local
/// VMs in the same project. Discovery alone never grants deletion rights.
fn local_ids(project: &str, ids: &mut BTreeSet<String>) -> Result<(), Failure> {
    let path = crate::state_dir().join("vms").join(project);
    let invalid = || {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("cannot verify local VM directory {}", path.display()),
        )
    };
    if !disks::local_directory(&path, project).map_err(|_| invalid())? {
        return Ok(());
    }
    for entry in fs::read_dir(&path).map_err(|_| invalid())? {
        let entry = entry.map_err(|_| invalid())?;
        if entry.file_type().map_err(|_| invalid())?.is_dir() {
            if let Some(key) = entry
                .file_name()
                .to_str()
                .filter(|key| crate::vm_create::valid_vm_id_segment(key))
            {
                ids.insert(format!("{project}/{key}"));
            }
        }
    }
    Ok(())
}

/// A missing YAML entry with a local bundle or runtime still blocks purge
/// before a lease. An already removed instance no longer needs cleanup.
pub(super) fn inventory(
    desired: &Desired,
    actual: &[Resource],
    runtime: &Value,
    actions: &mut Vec<Value>,
) -> Result<BTreeMap<String, Bundle>, Failure> {
    let env = &desired.environment;
    let project = &env.spec.project;
    let stack = stack_id(env);
    let mut ids = env
        .spec
        .vms
        .keys()
        .map(|name| vm_runtime_id(env, name))
        .collect::<BTreeSet<_>>();
    if let Some(cluster) = &desired.cluster {
        ids.extend(cluster.remote.keys().map(|name| vm_runtime_id(env, name)));
    }
    local_ids(project, &mut ids)?;
    let mut entries = BTreeMap::new();
    for vm in actual
        .iter()
        .filter(|r| matches!(r.kind.as_str(), "vm" | REMOTE_VM_KIND))
    {
        if !vm.name.split_once('/').is_some_and(|(owner, key)| {
            owner == project && crate::vm_create::valid_vm_id_segment(key)
        }) || entries.insert(vm.name.as_str(), vm).is_some()
        {
            actions.push(row(
                Unresolved,
                "vm",
                &vm.name,
                vm.labels.get("stack_id").map_or("unknown", String::as_str),
                "recorded VM does not uniquely match this project",
            ));
            continue;
        }
        ids.insert(vm.name.clone());
    }
    let mut live = BTreeMap::new();
    let invalid = || Failure::new(EXIT_SUPERVISOR, "cannot verify VM inventory before purge");
    for helper in runtime.as_array().ok_or_else(invalid)? {
        let id = helper["vm_id"].as_str().ok_or_else(invalid)?;
        if id
            .split_once('/')
            .is_some_and(|(p, key)| p == project && crate::vm_create::valid_vm_id_segment(key))
        {
            ids.insert(id.to_string());
        }
        if live.insert(id, helper).is_some() {
            return Err(invalid());
        }
    }
    let storage = Storage::read_only(&crate::state_dir());
    let mut targets = BTreeMap::new();
    for id in ids {
        let key = crate::vm_create::vm_id_basename(&id);
        let bundle = crate::state_dir().join("vms").join(&id);
        let entry = entries.get(id.as_str()).copied();
        let helper = live.get(id.as_str()).copied();
        let read = disks::bundle_manifest(&bundle, &id);
        let manifest = read.as_ref().ok().and_then(Option::as_ref);
        let local = env.spec.vms.contains_key(key);
        let retained = entry.is_some_and(|vm| vm.kind == REMOTE_VM_KIND)
            || manifest.is_some() && bundle.join(KEPT_MARKER).symlink_metadata().is_ok();
        let remote_host = desired.cluster.as_ref().and_then(|c| c.remote.get(key));
        let labels = manifest.map(|m| &m["labels"]).unwrap_or(&Value::Null);
        let manifest_owner = labels["stack_id"]
            .as_str()
            .or_else(|| manifest.and_then(|m| m["stack_id"].as_str()));
        let owner = manifest_owner
            .or_else(|| {
                manifest
                    .and_then(|m| m["managed-by"].as_str())
                    .filter(|owner| *owner != "vzctl")
            })
            .or_else(|| entry.and_then(|vm| vm.labels.get("stack_id").map(String::as_str)))
            .or(remote_host.map(String::as_str))
            .unwrap_or("unknown");
        let (mut action, mut reason) = if entry.is_some_and(|vm| !recorded_owner(vm, env)) {
            (Unresolved, "recorded ownership does not match the stack")
        } else if retained || (remote_host.is_some() && entry.is_none()) {
            (
                Keep,
                "VM belongs to another Mac or its disk was retained after a move",
            )
        } else if !local && entry.is_none() && manifest_owner != Some(stack.as_str()) {
            (Keep, "no declaration or ownership record for this stack")
        } else if let Err(message) = read {
            (Unresolved, message)
        } else if manifest.is_none() && helper.is_none() {
            (Keep, "already absent on this Mac")
        } else if !local {
            (Unresolved, "recorded local VM missing from configuration; restore its declaration or remove the verified instance first")
        } else if let Some(manifest) = manifest {
            let expected = entry.and_then(|vm| vm.labels.get("instance_id").map(String::as_str));
            if entry.is_none() && manifest_owner != Some(stack.as_str()) {
                (Unresolved, "no local stack ownership record for this VM")
            } else if instance(manifest).is_none()
                || manifest["vm_id"] != id
                || manifest
                    .get("labels")
                    .is_some_and(|labels| !labels.is_object())
                || crate::vm::verify_delete_manifest(&id, manifest, expected).is_err()
                || !owner_matches(manifest, project, &stack)
                || !owner_matches(labels, project, &stack)
            {
                (Unresolved, "VM owner or instance cannot be verified")
            } else if helper.is_some_and(|vm| !helper_matches(vm, &bundle, manifest)) {
                (
                    Unresolved,
                    "helper does not match the local bundle or instance",
                )
            } else {
                (
                    Delete,
                    "hard-stop the local helper and delete the managed bundle",
                )
            }
        } else {
            (Unresolved, "runtime without a verified local VM bundle")
        };

        let instance_id = manifest.and_then(instance);
        let for_vm = |mut item: Value| {
            item["vm_id"] = json!(id);
            if let Some(instance) = instance_id {
                item["instance_id"] = json!(instance);
            }
            item
        };
        let mut files = Vec::new();
        // Even when the manifest is missing, report visible disk paths in a
        // verified local directory. Such a VM can never be a deletion target.
        if manifest.is_some() || (read.is_err() && disks::local_directory(&bundle, &id) == Ok(true))
        {
            let manifest = manifest.unwrap_or(&Value::Null);
            if action == Delete
                && manifest["base"]
                    .get("read_only")
                    .is_some_and(|flag| flag != true)
            {
                action = Unresolved;
                reason = "VM manifest contradicts the read-only base image policy";
            }
            if let Some(path) = manifest["base"]["path"].as_str() {
                let name = manifest["base"]["name"].as_str().unwrap_or("base");
                let mut image = for_vm(row(
                    Keep,
                    "image",
                    name,
                    "image library",
                    "shared read-only base image",
                ));
                image["path"] = json!(path);
                image["read_only"] = json!(true);
                actions.push(image);
            }
            match disks::inspect(&storage, &bundle, &id, manifest) {
                Ok(disks) => {
                    if action == Delete && disks.iter().any(|d| d.problem.is_some()) {
                        action = Unresolved;
                        reason = "bundle contains an unverified disk";
                    }
                    for disk in &disks {
                        let (decision, why) = if action == Keep {
                            (Keep, reason)
                        } else if let Some(problem) = disk.problem {
                            (Unresolved, problem)
                        } else if disk.missing_volume() {
                            (
                                Keep,
                                "external volume is disconnected; disk stays on the volume",
                            )
                        } else if action == Unresolved {
                            (Unresolved, reason)
                        } else if disk.external {
                            (Delete, "managed external VM disk")
                        } else {
                            (Delete, "managed local VM disk")
                        };
                        let mut item = for_vm(row(decision, "disk", &disk.name, owner, why));
                        item["path"] = json!(disk.path);
                        item["external"] = json!(disk.external);
                        actions.push(item);
                    }
                    files = disks;
                }
                Err(problem) if action != Keep => {
                    action = Unresolved;
                    reason = problem;
                }
                Err(_) => {}
            }
        }
        let mut vm = for_vm(row(action, "vm", &id, owner, reason));
        if let Some(host) = remote_host {
            vm["host"] = json!(host);
        }
        if manifest.is_some() || read.is_err() {
            vm["path"] = json!(bundle);
        }
        if let Some(helper) = helper {
            vm["state"] = helper["state"].clone();
            if manifest.is_none() {
                vm["path"] = helper["bundle"].clone();
            }
        }
        actions.push(vm);
        if action == Delete {
            targets.insert(
                id,
                Bundle {
                    path: bundle,
                    instance: instance_id.ok_or_else(changed)?.to_string(),
                    manifest_hash: digest(manifest)?,
                    disks: files,
                },
            );
        }
    }
    Ok(targets)
}
