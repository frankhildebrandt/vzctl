use super::*;
use crate::config::ImageConfig;

pub(super) fn ensure_images(
    environment: &Environment,
    progress: &mut ProgressReporter,
) -> Result<(), Failure> {
    if library_is_away() && all_vms_exist(environment) {
        progress.log("image library is not connected; no VM needs it");
        return Ok(());
    }
    ensure_images_from_cache(
        environment,
        &crate::image_cli::images_dir(),
        progress,
        |args, progress| run_self(args, progress).map(|_| ()),
    )
}

/// True when the image library sits on a volume that cannot be used now.
fn library_is_away() -> bool {
    let storage = crate::storage::Storage::open(&crate::state_dir());
    storage.access(&storage.library_location()) != crate::storage::Access::Available
}

fn all_vms_exist(environment: &Environment) -> bool {
    let vms = crate::state_dir().join("vms");
    environment.spec.vms.keys().all(|name| {
        let bundle = vms.join(vm_runtime_id(environment, name));
        bundle.join("vm.json").is_file()
    })
}

/// Make every configured image usable: pull it, and bake/seal tagged images.
/// Untagged images stay unmodified upstream bases (no bake/seal).
pub(super) fn ensure_images_from_cache(
    environment: &Environment,
    images_dir: &Path,
    progress: &mut ProgressReporter,
    mut run: impl FnMut(&[&str], &mut ProgressReporter) -> Result<(), Failure>,
) -> Result<(), Failure> {
    for image in environment.spec.images.values() {
        match image.tag.as_deref() {
            None => ensure_pulled(image, images_dir, progress, &mut run)?,
            Some(tag) => ensure_sealed(image, tag, images_dir, progress, &mut run)?,
        }
    }
    Ok(())
}

/// Pull `image.from` unless the alias already has a local pull object.
fn ensure_pulled(
    image: &ImageConfig,
    images_dir: &Path,
    progress: &mut ProgressReporter,
    run: &mut impl FnMut(&[&str], &mut ProgressReporter) -> Result<(), Failure>,
) -> Result<(), Failure> {
    let existing = crate::image::resolve_alias_pulled(images_dir, &image.from)
        .map_err(|error| Failure::new(EXIT_OPERATION, error))?
        .is_some();
    if existing {
        return Ok(());
    }
    progress.log(format!("pull image {}", image.from));
    run(
        &["image", "pull", &image.from, "--format", "json"],
        progress,
    )
}

/// Pull, bake and seal `image.from` under `tag` unless already sealed.
fn ensure_sealed(
    image: &ImageConfig,
    tag: &str,
    images_dir: &Path,
    progress: &mut ProgressReporter,
    run: &mut impl FnMut(&[&str], &mut ProgressReporter) -> Result<(), Failure>,
) -> Result<(), Failure> {
    if crate::image::tagged_seal_ready(images_dir, &image.from, tag)
        .map_err(|error| Failure::new(EXIT_OPERATION, error))?
    {
        return Ok(());
    }
    ensure_pulled(image, images_dir, progress, run)?;
    for step in ["bake", "seal"] {
        progress.log(format!("{step} {}:{tag}", image.from));
        run(
            &["image", step, &image.from, "--tag", tag, "--format", "json"],
            progress,
        )?;
    }
    Ok(())
}

/// Base file for `vm create --from`: the sealed tag or the upstream object.
fn image_base_path(image: &ImageConfig, images_dir: &Path) -> Result<PathBuf, Failure> {
    let resolved = match image.tag.as_deref() {
        Some(tag) => crate::image::resolve_alias_tag(images_dir, &image.from, tag),
        None => crate::image::resolve_alias_pulled(images_dir, &image.from),
    };
    resolved
        .map_err(|error| Failure::new(EXIT_OPERATION, error))?
        .ok_or_else(|| {
            Failure::new(
                EXIT_OPERATION,
                format!(
                    "image {}{} missing after ensure_images",
                    image.from,
                    image
                        .tag
                        .as_deref()
                        .map(|tag| format!(":{tag}"))
                        .unwrap_or_default()
                ),
            )
        })
}

pub(super) fn ensure_vms(
    environment: &Environment,
    plan: &Plan,
    config_path: &Path,
    socket_path: &Path,
    progress: &mut ProgressReporter,
) -> Result<(), Failure> {
    ensure_vms_with(
        environment,
        plan,
        config_path,
        socket_path,
        progress,
        &crate::image_cli::images_dir(),
        run_self,
    )
}

pub(super) fn ensure_vms_with(
    environment: &Environment,
    plan: &Plan,
    config_path: &Path,
    socket_path: &Path,
    progress: &mut ProgressReporter,
    images_dir: &Path,
    mut create: impl FnMut(&[&str], &mut ProgressReporter) -> Result<Value, Failure>,
) -> Result<(), Failure> {
    for action in plan.actions.iter().filter(|action| action.deletes_vm()) {
        let _mutation = crate::vm::lock_bundle(&action.name)?;
        stop_one(&action.name, socket_path)?;
        wait_stopped(&action.name, socket_path)?;
        remove_managed_vm(&action.name)?;
    }
    let order = dependency_order(&environment.spec.vms)?;
    let config_dir = config::config_dir(config_path);
    for name in order {
        let runtime_id = vm_runtime_id(environment, &name);
        let create_job = format!("vm:{runtime_id}:create");
        let vm = &environment.spec.vms[&name];
        let action = plan
            .actions
            .iter()
            .find(|action| action.kind == "vm" && action.name == runtime_id);
        let replacement = action.filter(|action| action.replaces_vm());
        let fingerprint = creation_fingerprint(vm, &config_dir)?;
        let bundle = crate::state_dir().join("vms").join(&runtime_id);
        let replacement_lock = if let Some(action) = replacement {
            let mutation = crate::vm::lock_bundle(&runtime_id)?;
            needs_replacement(action, environment, vm, &bundle, &fingerprint)?.then_some(mutation)
        } else {
            None
        };
        if replacement_lock.is_none() && bundle.join("vm.json").is_file() {
            reuse_kept_bundle(&runtime_id, &bundle, environment, vm, &fingerprint)?;
            // A disk kept from an earlier move still has the sizing of then.
            let returned = action.is_some_and(PlanAction::brings_vm_here);
            let sizing = if replacement.is_some() || returned {
                Some(vm_sizing(vm)?)
            } else {
                None
            };
            if crate::vm::sync_resources(&runtime_id, sizing, vm.graphics)? {
                progress.log(format!(
                    "{runtime_id}: Ressourcenänderung wird beim nächsten VM-Start wirksam"
                ));
            }
            progress.log(format!("vm {runtime_id} already exists"));
            progress.job_skip(&create_job, "bereits vorhanden");
            continue;
        }
        let owned = vm_create_args(
            environment,
            &name,
            config_path,
            images_dir,
            plan.pins.as_ref(),
        )?;
        if let Some(_mutation) = replacement_lock {
            // Validate the exact create arguments before discarding the old disk.
            // Release the bundle lock here so the child can acquire it for create.
            crate::vm_create::check_replacement_inputs(owned[2..].iter().cloned(), images_dir)?;
            stop_one(&runtime_id, socket_path)?;
            wait_stopped(&runtime_id, socket_path)?;
            remove_managed_vm(&runtime_id)?;
        }
        let refs = owned.iter().map(String::as_str).collect::<Vec<_>>();
        progress.log(format!("create vm {runtime_id}"));
        progress.job_start(&create_job);
        match create(&refs, progress) {
            Ok(result) => {
                record_creation(&runtime_id, &fingerprint)?;
                add_cloud_init_summary_details(
                    progress,
                    &format!("vm:{runtime_id}:cloud-init"),
                    &result,
                );
                progress.job_done(&create_job);
            }
            Err(failure) => {
                progress.job_fail(&create_job, &failure.message);
                return Err(failure);
            }
        }
    }
    Ok(())
}

/// A failed later step can leave the plan asking to replace a VM that
/// already matches. Such bundles need neither an image nor a new seed.
fn needs_replacement(
    action: &PlanAction,
    environment: &Environment,
    vm: &VmConfig,
    bundle: &Path,
    fingerprint: &str,
) -> Result<bool, Failure> {
    let outdated = action.action == "recreate"
        && bundle.join("vm.json").is_file()
        && !created_from(bundle, fingerprint)?;
    Ok(outdated || !bundle_matches_vm(bundle, environment, vm)?)
}

pub(super) enum ReplacementCheck {
    BeforeImages,
    BeforeAttachments,
}

/// A network change can stop VMs well before ensure_vms. Check replacement
/// inputs before that happens, and again under the lock before disk removal.
pub(super) fn preflight_replacements(
    environment: &Environment,
    plan: &Plan,
    config_path: &Path,
    phase: ReplacementCheck,
) -> Result<(), Failure> {
    if !plan.actions.iter().any(PlanAction::replaces_vm) {
        return Ok(());
    }
    let config_dir = config::config_dir(config_path);
    let images_dir = crate::image_cli::images_dir();
    for (name, vm) in &environment.spec.vms {
        let id = vm_runtime_id(environment, name);
        let Some(action) = plan
            .actions
            .iter()
            .find(|action| action.name == id && action.replaces_vm())
        else {
            continue;
        };
        let bundle = crate::state_dir().join("vms").join(&id);
        let fingerprint = creation_fingerprint(vm, &config_dir)?;
        if !needs_replacement(action, environment, vm, &bundle, &fingerprint)? {
            continue;
        }
        if plan.pins.is_none() && matches!(phase, ReplacementCheck::BeforeImages) {
            // ensure_nets precedes ensure_images. A new base may still need
            // pulling or sealing, but its local seed inputs must already work.
            let image = &environment.spec.images[&vm.from];
            let cached = match &image.tag {
                Some(tag) => crate::image::tagged_seal_ready(&images_dir, &image.from, tag),
                None => crate::image::resolve_alias_pulled(&images_dir, &image.from)
                    .map(|p| p.is_some()),
            }
            .map_err(|error| Failure::new(EXIT_OPERATION, error))?;
            if !cached {
                crate::storage::Storage::open(&crate::state_dir()).require_for_create(&id)?;
                let cloud_init = vm.cloud_init.as_ref().map(|file| config_dir.join(file));
                crate::vm_create::check_replacement_seed(
                    cloud_init.as_deref(),
                    image.tag.is_none(),
                )?;
                continue;
            }
        }
        let args = vm_create_args(
            environment,
            name,
            config_path,
            &images_dir,
            plan.pins.as_ref(),
        )?;
        crate::vm_create::check_replacement_inputs(args.into_iter().skip(2), &images_dir)?;
    }
    Ok(())
}

fn vm_create_args(
    environment: &Environment,
    name: &str,
    config_path: &Path,
    images_dir: &Path,
    pins: Option<&lock::Verified>,
) -> Result<Vec<String>, Failure> {
    let vm = &environment.spec.vms[name];
    let config_dir = config::config_dir(config_path);
    let image_cfg = &environment.spec.images[&vm.from];
    let base_path = match pins {
        Some(pins) => pins.base(&vm.from)?,
        None => image_base_path(image_cfg, images_dir)?,
    };
    let size = disk_gib(&vm.disk)?;
    let mut owned = vec![
        "vm".to_string(),
        "create".to_string(),
        vm_runtime_id(environment, name),
        "--from".to_string(),
        base_path.to_string_lossy().into_owned(),
        "--disk".to_string(),
        size.to_string(),
        "--project".to_string(),
        environment.spec.project.clone(),
    ];
    if let Some(cpus) = vm.cpus {
        owned.extend(["--cpus".to_string(), cpus.to_string()]);
    }
    if let Some(memory) = &vm.memory {
        let mib = memory_mib(memory)?;
        owned.extend(["--memory".to_string(), format!("{mib}MiB")]);
    }
    if vm.graphics {
        owned.push("--graphics".into());
    }
    if let Some(network) = vm.networks.first() {
        owned.extend(["--network".to_string(), network.name.clone()]);
    }
    for role in &vm.roles {
        if role == "router" || role == "docker" {
            owned.extend(["--role".to_string(), role.clone()]);
        }
    }
    if let Some(cloud_init) = &vm.cloud_init {
        let path = config_dir.join(cloud_init);
        owned.extend([
            "--cloud-init".to_string(),
            path.to_string_lossy().into_owned(),
        ]);
    }
    for mount in declared_mounts(environment, name, &config_dir)? {
        owned.extend(["--mount".to_string(), mount.to_flag()]);
    }
    if vm.roles.iter().any(|role| role == "docker") {
        let project_dir = crate::mounts::resolve_project_dir(config_path)
            .map_err(|message| Failure::new(EXIT_INVALID_INPUT, message))?;
        let project_target = project_dir.to_string_lossy().into_owned();
        let has_project = vm.mounts.iter().any(|mount| {
            mount.source == crate::mounts::DOCKER_PROJECT_MOUNT_TAG
                || mount.target == project_target
        });
        if !has_project {
            let flag = crate::mounts::docker_project_mount_flag(&project_dir)
                .map_err(|message| Failure::new(EXIT_INVALID_INPUT, message))?;
            owned.extend(["--mount".to_string(), flag]);
        }
    }
    owned.extend(["--format".to_string(), "json".to_string()]);
    Ok(owned)
}

/// CPUs and memory (MiB) the config asks for, with the `vm create` defaults.
fn vm_sizing(vm: &VmConfig) -> Result<(u32, u64), Failure> {
    let memory_mib = match &vm.memory {
        Some(memory) => memory_mib(memory)?,
        None => crate::DEFAULT_VM_MEMORY_MIB,
    };
    Ok((vm.cpus.unwrap_or(crate::DEFAULT_VM_CPUS), memory_mib))
}

pub(super) fn start_helpers(
    environment: &Environment,
    socket_path: &Path,
    progress: &mut ProgressReporter,
) -> Result<(), Failure> {
    for name in dependency_order(&environment.spec.vms)? {
        let runtime_id = vm_runtime_id(environment, &name);
        let job_id = format!("vm:{runtime_id}:start");
        let bundle = crate::state_dir().join("vms").join(&runtime_id);
        progress.log(format!("start vm {runtime_id}"));
        progress.job_start(&job_id);
        if let Err(failure) = rpc(
            socket_path,
            "vm.start",
            json!({"vm_id": runtime_id, "bundle": bundle}),
        ) {
            progress.job_fail(&job_id, &failure.message);
            return Err(failure);
        }
        progress.job_done(&job_id);
    }
    Ok(())
}

pub(super) fn await_helpers(
    environment: &Environment,
    socket_path: &Path,
    progress: &mut ProgressReporter,
) -> Result<(), Failure> {
    let wanted = environment
        .spec
        .vms
        .keys()
        .map(|name| vm_runtime_id(environment, name))
        .collect::<BTreeSet<_>>();
    // Boot + vsock agent; docker-role cloud-init can lag, but agent itself is early.
    let has_docker = environment
        .spec
        .vms
        .values()
        .any(|vm| vm.roles.iter().any(|role| role == "docker"));
    let budget = if has_docker { 180 } else { 120 };
    let deadline = Instant::now() + Duration::from_secs(budget);
    let mut last_status = String::new();
    let mut last_report = Instant::now() - Duration::from_secs(5);
    let mut completed = BTreeSet::new();
    for vm_id in &wanted {
        progress.job_start(&format!("vm:{vm_id}:agent"));
    }
    loop {
        let records = rpc(socket_path, "vm.list", json!({}))?;
        let failed = failed_helper_diagnostics(&records, &wanted);
        if !failed.is_empty() {
            for diagnostic in &failed {
                if let Some((vm_id, message)) = diagnostic.split_once(": ") {
                    progress.job_fail(&format!("vm:{vm_id}:agent"), message);
                }
            }
            return Err(Failure::new(
                EXIT_OPERATION,
                format!("helpers failed: {}", failed.join(", ")),
            ));
        }
        let running = records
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
            .collect::<BTreeSet<_>>();
        let mut ready = BTreeSet::new();
        let mut pending = Vec::new();
        for vm_id in &wanted {
            if !running.contains(vm_id) {
                pending.push(format!("{vm_id} (helper)"));
                continue;
            }
            match rpc(socket_path, "vm.agent.health", json!({ "vm_id": vm_id })) {
                Ok(_) => {
                    ready.insert(vm_id.clone());
                    if completed.insert(vm_id.clone()) {
                        progress.job_done(&format!("vm:{vm_id}:agent"));
                    }
                }
                Err(_) => pending.push(format!("{vm_id} (agent)")),
            }
        }
        if ready.len() == wanted.len() {
            progress.log(format!("agents ready ({})", ready.len()));
            return Ok(());
        }
        let status = format!("waiting: {}", pending.join(", "));
        if status != last_status || last_report.elapsed() >= Duration::from_secs(5) {
            progress.log(status.clone());
            last_status = status;
            last_report = Instant::now();
        }
        if Instant::now() >= deadline {
            for vm_id in wanted.difference(&ready) {
                progress.job_fail(
                    &format!("vm:{vm_id}:agent"),
                    "Guest Agent nicht rechtzeitig bereit",
                );
            }
            return Err(Failure::new(
                EXIT_OPERATION,
                format!("helpers/agents not ready: {}", pending.join(", ")),
            ));
        }
        std::thread::sleep(Duration::from_millis(500));
    }
}

pub(super) fn failed_helper_diagnostics(records: &Value, wanted: &BTreeSet<String>) -> Vec<String> {
    records
        .as_array()
        .into_iter()
        .flatten()
        .filter(|record| record["state"].as_str() == Some("failed"))
        .filter_map(|record| {
            let vm_id = record["vm_id"].as_str().or_else(|| record["id"].as_str())?;
            if !wanted.contains(vm_id) {
                return None;
            }
            let message = record["last_error"]
                .as_str()
                .map(safe_status_text)
                .unwrap_or_else(|| "helper exited unexpectedly".to_string());
            Some(format!("{vm_id}: {message}"))
        })
        .collect()
}

pub(super) fn stop_helpers(
    environment: &Environment,
    socket_path: &Path,
    force: bool,
) -> Result<(), Failure> {
    let mut order = dependency_order(&environment.spec.vms)?;
    order.reverse();
    for name in order {
        let runtime_id = vm_runtime_id(environment, &name);
        if force {
            // Stack remove / purge: hard-kill, no data-loss courtesy.
            // Bookkeeping is cleared immediately; brief settle so disk handles drop.
            let _ = rpc(
                socket_path,
                "vm.stop",
                json!({"vm_id": runtime_id, "force": true}),
            );
            std::thread::sleep(Duration::from_millis(250));
        } else {
            stop_one(&runtime_id, socket_path)?;
            wait_stopped(&runtime_id, socket_path)?;
        }
    }
    Ok(())
}

pub(super) fn stop_one(vm_id: &str, socket_path: &Path) -> Result<(), Failure> {
    rpc(socket_path, "vm.stop", json!({"vm_id": vm_id})).map(|_| ())
}

pub(super) fn wait_stopped(vm_id: &str, socket_path: &Path) -> Result<(), Failure> {
    wait_stopped_until(vm_id, socket_path, Duration::from_secs(30))
}

fn is_active(vm_id: &str, socket_path: &Path) -> Result<bool, Failure> {
    let records = rpc(socket_path, "vm.list", json!({}))?;
    Ok(records.as_array().into_iter().flatten().any(|record| {
        record["vm_id"] == vm_id && matches!(record["state"].as_str(), Some("starting" | "running"))
    }))
}

pub(super) fn wait_stopped_until(
    vm_id: &str,
    socket_path: &Path,
    timeout: Duration,
) -> Result<(), Failure> {
    let deadline = Instant::now() + timeout;
    loop {
        if !is_active(vm_id, socket_path)? {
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

/// Stops a VM whose attachments are about to change; `start_helpers` starts
/// it again if the stack still wants it.
pub(super) fn stop_for_network_change(
    vm_id: &str,
    socket_path: &Path,
    progress: &mut ProgressReporter,
) -> Result<(), Failure> {
    if !is_active(vm_id, socket_path)? {
        return Ok(());
    }
    let _mutation = crate::vm::lock_bundle(vm_id)?;
    progress.log(format!("vm {vm_id}: stopping it, its network changes"));
    stop_one(vm_id, socket_path)?;
    wait_stopped(vm_id, socket_path)
}

/// Purge clears the recorded resources at stack.finish. A VM removed from
/// YAML since the last apply is no longer in the confirmed deletion set.
/// Never erase its history while the disk or a live runtime is still there.
pub(super) fn check_purge_inventory(
    environment: &Environment,
    actual: &[Resource],
    socket_path: &Path,
) -> Result<(), Failure> {
    let mut missing = BTreeSet::new();
    for vm in actual.iter().filter(|resource| resource.kind == "vm") {
        let (_, key) = vm
            .name
            .split_once('/')
            .filter(|(project, key)| {
                *project == environment.spec.project && crate::vm_create::valid_vm_id_segment(key)
            })
            .ok_or_else(|| {
                Failure::new(
                    EXIT_INVALID_INPUT,
                    format!("recorded VM {} does not match the project", vm.name),
                )
            })?;
        if !environment.spec.vms.contains_key(key) {
            missing.insert(vm.name.as_str());
        }
    }
    if missing.is_empty() {
        return Ok(());
    }
    // Already removed through the app or a prior manual cleanup is fine.
    let runtime = rpc(socket_path, "vm.list", json!({}))?;
    let active = runtime
        .as_array()
        .and_then(|entries| {
            entries
                .iter()
                .map(|vm| vm["vm_id"].as_str())
                .collect::<Option<BTreeSet<_>>>()
        })
        .ok_or_else(|| Failure::new(EXIT_SUPERVISOR, "cannot verify VM inventory before purge"))?;
    let bundles = crate::state_dir().join("vms");
    let unresolved = missing
        .into_iter()
        .filter(|id| {
            !fs::symlink_metadata(bundles.join(id))
                .is_err_and(|error| error.kind() == std::io::ErrorKind::NotFound)
                || active.contains(id)
        })
        .collect::<Vec<_>>();
    if unresolved.is_empty() {
        return Ok(());
    }
    Err(Failure::new(
        EXIT_INVALID_INPUT,
        format!(
            "cannot purge: recorded VMs are missing from the current configuration: {}. Inspect these IDs and restore their declarations or remove the confirmed instances first",
            unresolved.join(", ")
        ),
    ))
}

pub(super) fn purge_managed(
    environment: &Environment,
    socket_path: &Path,
    progress: &mut ProgressReporter,
) -> Result<(), Failure> {
    for name in environment.spec.vms.keys() {
        let runtime_id = vm_runtime_id(environment, name);
        // vm delete --force already supports runtime-only orphans. Propagate
        // errors for an unverified directory instead of forgetting ownership.
        run_self(
            &["vm", "delete", &runtime_id, "--force", "--format", "json"],
            progress,
        )?;
    }
    let snapshot = rpc(socket_path, "net.list", json!({}))?;
    for network in snapshot["networks"].as_array().into_iter().flatten() {
        if network["project"] == environment.spec.project
            && network["stack"] == stack_id(environment)
            && network["labels"]["managed-by"] == "vzctl"
        {
            rpc(
                socket_path,
                "net.delete",
                json!({
                    "name": network.get("id").unwrap_or(&network["name"]),
                    "project": environment.spec.project,
                }),
            )?;
        }
    }
    Ok(())
}

pub(super) fn remove_managed_vm(vm_id: &str) -> Result<(), Failure> {
    let bundle = crate::state_dir().join("vms").join(vm_id);
    let manifest = bundle.join("vm.json");
    if !manifest.is_file() {
        return Ok(());
    }
    let value: Value = serde_json::from_slice(&fs::read(&manifest).map_err(|error| {
        Failure::new(
            EXIT_OPERATION,
            format!("read {}: {error}", manifest.display()),
        )
    })?)
    .map_err(|error| {
        Failure::new(
            EXIT_OPERATION,
            format!("parse {}: {error}", manifest.display()),
        )
    })?;
    if value["managed-by"] != "vzctl" {
        return Err(Failure::new(
            EXIT_OPERATION,
            format!("refusing to purge unmanaged VM bundle {}", bundle.display()),
        ));
    }
    crate::storage::Storage::open(&crate::state_dir())
        .remove_bundle(&bundle, false)
        .map(drop)
}

/// True when an existing bundle already reflects the desired root capacity,
/// roles and vmnet NIC addresses (docker-backend nets are logical and not in
/// identity).
pub(super) fn bundle_matches_vm(
    bundle: &Path,
    environment: &Environment,
    vm: &VmConfig,
) -> Result<bool, Failure> {
    let manifest = bundle.join("vm.json");
    if !manifest.is_file() {
        return Ok(false);
    }
    let value: Value = serde_json::from_slice(&fs::read(&manifest).map_err(|error| {
        Failure::new(
            EXIT_OPERATION,
            format!("read {}: {error}", manifest.display()),
        )
    })?)
    .map_err(|error| {
        Failure::new(
            EXIT_OPERATION,
            format!("parse {}: {error}", manifest.display()),
        )
    })?;
    if value["disks"]["root"]["size_gib"].as_u64() != Some(disk_gib(&vm.disk)?) {
        return Ok(false);
    }
    let mut actual_roles = value["roles"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|item| item.as_str().map(str::to_string))
        .collect::<Vec<_>>();
    actual_roles.sort();
    let mut desired_roles = vm.roles.clone();
    desired_roles.sort();
    if actual_roles != desired_roles {
        return Ok(false);
    }
    let nics = value["identity"]["nics"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default();
    if vm.networks.is_empty() {
        // The supervisor chooses the address when no network is declared.
        // A retry must not replace the freshly created disk for having one.
        return Ok(nics.is_empty() || (nics.len() == 1 && nics[0]["automatic"] == true));
    }
    let mut expected = vm
        .networks
        .iter()
        .filter(|nic| {
            !environment
                .spec
                .networks
                .get(&nic.name)
                .is_some_and(|network| network.backend == config::NetworkBackend::Docker)
        })
        .map(|nic| (nic.ip.as_str(), nic.name.as_str()))
        .collect::<BTreeMap<_, _>>();
    for nic in nics {
        let Some(address) = nic["address"].as_str() else {
            return Ok(false);
        };
        let Some(name) = expected.remove(address) else {
            return Ok(false);
        };
        // Older bundles recorded addresses only.
        if nic["network"]
            .as_str()
            .is_some_and(|network| network != name)
        {
            return Ok(false);
        }
    }
    Ok(expected.is_empty())
}

pub(super) fn disk_gib(value: &str) -> Result<u64, Failure> {
    crate::units::parse_vm_disk_gib(value)
        .map_err(|message| Failure::new(EXIT_INVALID_INPUT, message))
}

pub(super) fn memory_mib(value: &str) -> Result<u64, Failure> {
    crate::vm_create::parse_memory_mib(value)
        .map_err(|message| Failure::new(EXIT_INVALID_INPUT, message))
}

pub(super) fn vm_runtime_id(environment: &Environment, config_name: &str) -> String {
    crate::vm_create::runtime_vm_id(&environment.spec.project, config_name)
}
