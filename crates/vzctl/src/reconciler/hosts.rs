//! Stacks shared by several Macs: what this Mac wants, and how VMs that move
//! between Macs show up in the plan.
//!
//! A VM on another Mac is a `remote_vm` resource. The recorded state thereby
//! knows the difference between a VM that left the config (deleted, as ever)
//! and one whose `host` changed (stopped, disk kept).
use super::*;
use crate::cluster::{self, Ownership};

pub(super) const REMOTE_VM_KIND: &str = "remote_vm";

/// Marks the bundle of a VM that moved away. Tells a kept disk from one that
/// an interrupted apply has just created.
pub(super) const KEPT_MARKER: &str = "moved-away";

/// The config as this Mac sees it, its resources and their hash.
pub(super) struct Desired {
    pub(super) environment: Environment,
    pub(super) resources: Vec<Resource>,
    pub(super) digest: String,
    pub(super) revision: String,
    /// `None` for a stack without `spec.hosts`.
    pub(super) cluster: Option<ClusterReport>,
}

pub(super) struct ClusterReport {
    pub(super) host: Option<String>,
    pub(super) remote: BTreeMap<String, String>,
    pub(super) warnings: Vec<String>,
}

impl ClusterReport {
    pub(super) fn json(&self) -> Value {
        json!({ "host": self.host, "remote_vms": self.remote, "warnings": self.warnings })
    }
}

pub(super) fn desired_state(
    options: &Options,
    mode: Mode,
    actual: &[Resource],
    pins: Option<&lock::Verified>,
) -> Result<Desired, Failure> {
    let state_dir = crate::state_dir();
    let (stack, revision) = load_config_with_revision(&options.config)?;
    let clustered = !stack.spec.hosts.is_empty();
    let ownership = if clustered && mode == Mode::Down {
        down_ownership(&stack, &state_dir, actual)
    } else {
        cluster::ownership(&stack, &state_dir)?
    };
    let warnings = if mode == Mode::Down {
        Vec::new()
    } else {
        cluster::warnings(&stack, &ownership)
    };
    // The portable lock describes the entire stack, including remote Macs.
    if let Some(pins) = pins {
        pins.recheck(&options.config, &stack)?;
    }
    // Include even newly declared remote VMs in a down report. They must
    // not become new entries in this Mac's recorded resources.
    let remote = stack
        .spec
        .vms
        .iter()
        .filter(|(name, _)| !ownership.local.contains(*name))
        .map(|(name, vm)| (name.clone(), vm.host.clone().unwrap_or_default()))
        .collect();
    let environment = cluster::restrict(stack, &ownership.local);
    let mut resources = desired_resources(&environment)?;
    append_input_resources(&environment, &options.config, &state_dir, &mut resources)?;
    append_remote_vms(&environment, &ownership.remote, &mut resources);
    let digest = desired_hash(&environment, &resources)?;
    let digest = match pins {
        Some(pins) => locked_generation(&digest, &pins.digest()?),
        None => digest,
    };
    Ok(Desired {
        environment,
        resources,
        digest,
        revision,
        cluster: clustered.then_some(ClusterReport {
            host: ownership.host,
            remote,
            warnings,
        }),
    })
}

/// `down` covers what this Mac runs for the stack, whatever the config says
/// now. It therefore also works after the Mac or a VM left the config's
/// `hosts`, and never touches a disk kept from an earlier move.
fn down_ownership(environment: &Environment, state_dir: &Path, actual: &[Resource]) -> Ownership {
    let recorded = |kind: &str, name: &str| {
        let id = vm_runtime_id(environment, name);
        actual
            .iter()
            .any(|resource| resource.kind == kind && resource.name == id)
    };
    let mut ownership = cluster::ownership(environment, state_dir).unwrap_or(Ownership {
        host: None,
        local: BTreeSet::new(),
        remote: BTreeMap::new(),
    });
    for (name, vm) in &environment.spec.vms {
        if recorded("vm", name) {
            ownership.local.insert(name.clone());
            ownership.remote.remove(name);
        } else if recorded(REMOTE_VM_KIND, name) && !ownership.local.contains(name) {
            let host = vm.host.clone().unwrap_or_default();
            ownership.remote.insert(name.clone(), host);
        } else {
            // Not seen by apply yet: leave the first sight to it.
            ownership.remote.remove(name);
        }
    }
    ownership
}

fn append_remote_vms(
    environment: &Environment,
    remote: &BTreeMap<String, String>,
    resources: &mut Vec<Resource>,
) {
    for (name, host) in remote {
        resources.push(Resource {
            kind: REMOTE_VM_KIND.into(),
            name: vm_runtime_id(environment, name),
            labels: BTreeMap::from([
                ("managed-by".into(), "vzctl".into()),
                ("project".into(), environment.spec.project.clone()),
                ("stack_id".into(), stack_id(environment)),
                ("spec".into(), json!({ "host": host }).to_string()),
            ]),
            state: "remote".into(),
        });
    }
}

/// VMs whose `host` changed since the last apply, by runtime ID.
pub(super) struct Moves {
    /// Ran here, now belongs to another Mac.
    away: BTreeSet<String>,
    /// Belonged to another Mac, now runs here.
    here: BTreeSet<String>,
}

impl Moves {
    pub(super) fn between(desired: &[Resource], actual: &[Resource]) -> Self {
        let names = |resources: &[Resource], kind: &str| {
            resources
                .iter()
                .filter(|resource| resource.kind == kind)
                .map(|resource| resource.name.clone())
                .collect::<BTreeSet<_>>()
        };
        let both = |left: BTreeSet<String>, right: BTreeSet<String>| {
            left.intersection(&right).cloned().collect::<BTreeSet<_>>()
        };
        Self {
            away: both(names(actual, "vm"), names(desired, REMOTE_VM_KIND)),
            here: both(names(actual, REMOTE_VM_KIND), names(desired, "vm")),
        }
    }

    /// Whether the plan shows this resource as part of a move instead of as
    /// its own change: the VM record itself and the workloads on its disk.
    pub(super) fn covers(&self, resource: &Resource) -> bool {
        match resource.kind.as_str() {
            "vm" | REMOTE_VM_KIND => {
                self.away.contains(&resource.name) || self.here.contains(&resource.name)
            }
            kind if is_workload(kind) => {
                let project = resource.labels.get("project").map_or("", String::as_str);
                resource.name.split_once('/').is_some_and(|(vm, _)| {
                    self.away
                        .contains(&crate::vm_create::runtime_vm_id(project, vm))
                })
            }
            _ => false,
        }
    }

    /// Both directions are breaking, so nothing moves unattended.
    pub(super) fn actions(&self) -> Vec<PlanAction> {
        let action = |action, name: &String, reason: &str| PlanAction {
            action,
            kind: "vm".into(),
            name: name.clone(),
            breaking: true,
            reason: reason.into(),
        };
        let away = self.away.iter().map(|name| {
            action(
                "retain",
                name,
                "VM moved to another Mac; it is stopped here and its disk is kept",
            )
        });
        let here = self.here.iter().map(|name| {
            action(
                "create",
                name,
                "VM moved here from another Mac; its data is not copied (empty disk, or the one kept here earlier)",
            )
        });
        away.chain(here).collect()
    }
}

impl PlanAction {
    pub(super) fn retains_vm(&self) -> bool {
        self.kind == "vm" && self.action == "retain"
    }

    /// Unlike the creation of a new VM, which breaks nothing.
    pub(super) fn brings_vm_here(&self) -> bool {
        self.kind == "vm" && self.action == "create" && self.breaking
    }
}

/// Stops VMs that moved to another Mac. Their disks stay untouched; only
/// `vzctl vm delete` removes them.
pub(super) fn retain_moved_vms(
    plan: &Plan,
    socket_path: &Path,
    progress: &mut ProgressReporter,
) -> Result<(), Failure> {
    for action in plan.actions.iter().filter(|action| action.retains_vm()) {
        let _mutation = crate::vm::lock_bundle(&action.name)?;
        progress.log(format!(
            "vm {} moved to another Mac: stopping it, disk is kept",
            action.name
        ));
        stop_one(&action.name, socket_path)?;
        wait_stopped(&action.name, socket_path)?;
        let bundle = crate::state_dir().join("vms").join(&action.name);
        if bundle.join("vm.json").is_file() {
            fs::write(bundle.join(KEPT_MARKER), []).map_err(|error| {
                Failure::new(
                    EXIT_OPERATION,
                    format!("mark kept disk of {}: {error}", action.name),
                )
            })?;
        }
    }
    Ok(())
}

/// A disk kept from an earlier move is reused only if it still fits.
pub(super) fn reuse_kept_bundle(
    runtime_id: &str,
    bundle: &Path,
    environment: &Environment,
    vm: &VmConfig,
    fingerprint: &str,
) -> Result<(), Failure> {
    let marker = bundle.join(KEPT_MARKER);
    if !marker.exists() {
        return Ok(());
    }
    if !bundle_matches_vm(bundle, environment, vm)? || created_differently(bundle, fingerprint)? {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!(
                "VM {runtime_id} moved back to this Mac, but the disk kept here does not match \
                 its config (image, cloud-init, disk size, roles or IPs). Restore the old values, or delete the kept \
                 disk with `vzctl vm delete {runtime_id}` and apply again"
            ),
        ));
    }
    fs::remove_file(&marker).map_err(|error| {
        Failure::new(
            EXIT_OPERATION,
            format!("reuse kept disk of {runtime_id}: {error}"),
        )
    })
}
