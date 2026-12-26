//! A purge selects concrete local instances, never all VMs with a matching
//! name. Preview, admission and the checks under the mutation locks all use
//! this same inventory. Only execution creates locks or a journal.
mod disks;
mod networks;
mod vms;

use super::*;
use crate::storage::Storage;
use networks::Networks;
use vms::Bundle;

#[derive(Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
enum Action {
    Delete,
    Keep,
    Unresolved,
}

use Action::*;

fn row(action: Action, kind: &str, name: &str, owner: &str, reason: &str) -> Value {
    json!({
        "action": action, "kind": kind, "name": name, "owner": owner,
        "reason": reason, "breaking": action == Delete,
    })
}

fn digest(data: impl Serialize) -> Result<String, Failure> {
    let bytes = serde_json::to_vec(&data)
        .map_err(|error| Failure::new(EXIT_OPERATION, format!("serialize purge plan: {error}")))?;
    Ok(hex::encode(Sha256::digest(bytes)))
}

fn changed() -> Failure {
    Failure::new(
        EXIT_INVALID_INPUT,
        "purge plan changed. Review a new preview with `vzctl down --purge --dry-run`",
    )
}

/// Keep only hashes in the journal. After a partial purge some targets may
/// already be gone, but a resume must never select a new one.
#[derive(Deserialize, Serialize)]
pub(super) struct Binding {
    scope: String,
    targets: BTreeSet<String>,
}

pub(super) struct PurgePlan {
    id: String,
    revision: String,
    config: PathBuf,
    actions: Vec<Value>,
    vms: BTreeMap<String, Bundle>,
    lock_ids: BTreeSet<String>,
    networks: Networks,
    pub(super) binding: Binding,
}

pub(super) struct Locks {
    _config: config::ConfigLock,
    _storage: fs::File,
    _bundles: Vec<crate::vm::BundleLock>,
}

impl PurgePlan {
    pub(super) fn read(
        options: &Options,
        desired: &Desired,
        actual: &[Resource],
        socket: &Path,
    ) -> Result<Self, Failure> {
        let env = &desired.environment;
        let stack = stack_id(env);
        let config =
            fs::canonicalize(config::config_path(&options.config)).map_err(|_| changed())?;
        let host = if desired.cluster.is_some() {
            crate::cluster::host_name(&crate::state_dir())?
        } else {
            None
        };
        let mut actions = Vec::new();
        if desired.cluster.is_some() && host.is_none() {
            actions.push(row(
                Unresolved,
                "host",
                "local",
                &stack,
                "local cluster identity is unknown",
            ));
        }
        let runtime = rpc(socket, "vm.list", json!({}))?;
        let vms = vms::inventory(desired, actual, &runtime, &mut actions)?;
        let nets = rpc(socket, "net.list", json!({}))?;
        let mut networks = Networks::inspect(env, actual, &nets, &vms, &mut actions)?;
        networks.inspect_ports(env, &vms, socket, &mut actions)?;
        let directory =
            fs::canonicalize(config::config_dir(&options.config)).map_err(|_| changed())?;
        retained_resources(env, actual, &directory, &mut actions);
        protect_retained_files(&config, &vms, &mut actions);
        cleanup_actions(env, &mut actions);
        let scope = digest((
            &config,
            &directory,
            &desired.revision,
            &desired.digest,
            &host,
            actual,
        ))?;
        let mut targets = BTreeSet::new();
        for target in &vms {
            targets.insert(digest(target)?);
        }
        for target in networks.deletions() {
            targets.insert(digest(target)?);
        }
        let binding = Binding { scope, targets };
        // Include the live helper generation without including unrelated
        // stacks, timestamps, VM statistics or disk contents.
        let helpers = runtime
            .as_array()
            .into_iter()
            .flatten()
            .filter(|vm| vm["vm_id"].as_str().is_some_and(|id| vms.contains_key(id)))
            .map(|vm| {
                (
                    &vm["vm_id"],
                    &vm["bundle"],
                    &vm["state"],
                    &vm["pid"],
                    &vm["helper_start_us"],
                )
            })
            .collect::<Vec<_>>();
        let id = digest((&binding, &actions, helpers))?;
        // Also lock absent local IDs. A concurrent create must not silently
        // resurrect one while purge clears the recorded resources.
        let lock_ids = env
            .spec
            .vms
            .keys()
            .map(|name| vm_runtime_id(env, name))
            .chain(
                actual
                    .iter()
                    .filter(|r| r.kind == "vm")
                    .map(|r| r.name.clone()),
            )
            .collect();
        let plan = Self {
            id,
            revision: desired.revision.clone(),
            config,
            actions,
            vms,
            lock_ids,
            networks,
            binding,
        };
        plan.check_config(options)?;
        Ok(plan)
    }

    fn executable(&self) -> bool {
        self.actions.iter().all(|a| a["action"] != "unresolved")
    }

    pub(super) fn report(&self, stack: &str, dry_run: bool) -> Value {
        let message = if !dry_run {
            "down --purge completed"
        } else if self.executable() {
            "Purge preview. Review the resources before confirming with --plan-id."
        } else {
            "Purge blocked. Resolve the unverified resources and request a new preview."
        };
        let mut output = json!({
            "message": message, "changed": !dry_run, "stack_id": stack,
            "dry_run": dry_run, "plan_id": self.id, "config_revision": self.revision,
            "executable": self.executable(), "actions": self.actions,
        });
        if !dry_run {
            let abandoned = self
                .vms
                .values()
                .flat_map(|vm| &vm.disks)
                .filter(|disk| disk.missing_volume())
                .map(|disk| &disk.path)
                .collect::<Vec<_>>();
            output["abandoned_disks"] = json!(abandoned);
        }
        output
    }

    pub(super) fn require(&self, expected: Option<&str>) -> Result<(), Failure> {
        if expected.is_some_and(|id| id != self.id) {
            return Err(changed());
        }
        if !self.executable() {
            let problems = self
                .actions
                .iter()
                .filter(|a| a["action"] == "unresolved")
                .map(|a| {
                    format!(
                        "{}: {}",
                        a["name"].as_str().unwrap_or("?"),
                        a["reason"].as_str().unwrap_or("?")
                    )
                })
                .collect::<Vec<_>>()
                .join("; ");
            return Err(Failure::new(EXIT_INVALID_INPUT,
                format!("cannot purge: {problems}. Resolve ownership and review a new preview with `vzctl down --purge --dry-run`")));
        }
        Ok(())
    }

    pub(super) fn check_journal(&self, journal: &Value) -> Result<(), Failure> {
        let payload = journal["payload"]
            .as_str()
            .and_then(|raw| serde_json::from_str::<Value>(raw).ok());
        let saved = payload
            .filter(|p| p["mode"] == "down" && p["purge"] == true)
            .and_then(|payload| {
                serde_json::from_value::<Binding>(payload["purge_plan"].clone()).ok()
            });
        if saved.is_some_and(|saved| {
            saved.scope == self.binding.scope && self.binding.targets.is_subset(&saved.targets)
        }) {
            return Ok(());
        }
        Err(Failure::new(EXIT_INCOMPLETE_JOURNAL,
            "purge targets changed or the journal has no verified plan. Inspect and abort the journal, then review a new `vzctl down --purge --dry-run`"))
    }

    pub(super) fn lock(&self) -> Result<Locks, Failure> {
        let _config = config::ConfigLock::acquire(&self.config)
            .map_err(|message| Failure::new(EXIT_OPERATION, message))?;
        let _storage = Storage::read_only(&crate::state_dir()).lock_shared()?;
        let _bundles = self
            .lock_ids
            .iter()
            .map(|id| crate::vm::lock_bundle(id))
            .collect::<Result<Vec<_>, _>>()?;
        Ok(Locks {
            _config,
            _storage,
            _bundles,
        })
    }

    /// Once the lease is ours, re-read the inventory and the entire plan
    /// under all bundle locks before even the first edge or controller change.
    pub(super) fn recheck(
        &self,
        options: &Options,
        socket: &Path,
        stack: &str,
    ) -> Result<(), Failure> {
        let state = rpc(socket, "stack.inspect", json!({"stack_id": stack}))?;
        let actual = actual_resources(&state)?;
        let desired = desired_state(options, Mode::Down, &actual, None)?;
        if stack_id(&desired.environment) != stack {
            return Err(changed());
        }
        Self::read(options, &desired, &actual, socket)?.require(Some(&self.id))?;
        // A non-cooperating writer might have replaced a manifest while
        // the inventory was in flight. Check all instances after the final RPC.
        self.verify_files(options)
    }

    fn check_config(&self, options: &Options) -> Result<(), Failure> {
        let current =
            fs::canonicalize(config::config_path(&options.config)).map_err(|_| changed())?;
        if current != self.config || file_fingerprint(&current)?.as_ref() != Some(&self.revision) {
            return Err(changed());
        }
        Ok(())
    }

    pub(super) fn verify_files(&self, options: &Options) -> Result<(), Failure> {
        self.check_config(options)?;
        for (id, bundle) in &self.vms {
            bundle.verify(id)?;
        }
        Ok(())
    }

    pub(super) fn stop(
        &self,
        options: &Options,
        env: &Environment,
        socket: &Path,
    ) -> Result<(), Failure> {
        self.verify_files(options)?;
        for name in dependency_order(&env.spec.vms)?.into_iter().rev() {
            let id = vm_runtime_id(env, &name);
            if let Some(bundle) = self.vms.get(&id) {
                bundle.verify(&id)?;
                rpc(socket, "vm.stop", json!({"vm_id": id, "force": true}))?;
                thread::sleep(Duration::from_millis(250));
            }
        }
        Ok(())
    }

    pub(super) fn detach(
        &self,
        options: &Options,
        env: &Environment,
        socket: &Path,
    ) -> Result<(), Failure> {
        self.verify_files(options)?;
        self.networks.detach(env, socket)
    }

    pub(super) fn destroy(
        &self,
        options: &Options,
        env: &Environment,
        socket: &Path,
    ) -> Result<(), Failure> {
        self.verify_files(options)?;
        self.networks.verify_detached(&self.vms, socket)?;
        self.networks.verify_ports(env, &self.vms, socket)?;
        for (id, bundle) in &self.vms {
            bundle.verify(id)?;
            // The parent already holds every lock. A vm delete subprocess
            // would have to drop that protection to reacquire the same lock.
            rpc(socket, "vm.purge", json!({"vm_id": id}))?;
            bundle.verify(id)?;
            let files = bundle
                .disks
                .iter()
                .filter_map(|d| d.delete_path.clone())
                .collect::<Vec<_>>();
            Storage::remove_confirmed_bundle(&bundle.path, &files)?;
        }
        self.networks.delete(env, socket)
    }

    pub(super) fn remove_ports(&self, env: &Environment, socket: &Path) -> Result<(), Failure> {
        self.networks.verify_ports(env, &self.vms, socket)?;
        purge_ports(env, socket)
    }
}

fn retained_resources(
    env: &Environment,
    actual: &[Resource],
    directory: &Path,
    actions: &mut Vec<Value>,
) {
    let mut volumes = env
        .spec
        .volumes
        .clone()
        .into_iter()
        .collect::<BTreeSet<_>>();
    for resource in actual.iter().filter(|r| r.kind == "volume") {
        if let Some(path) = recorded_spec(resource).as_str() {
            volumes.insert((resource.name.clone(), path.to_string()));
        }
    }
    for (name, path) in volumes {
        let mut volume = row(
            Keep,
            "volume",
            &name,
            "host",
            "host directory shared with the guest",
        );
        volume["path"] = json!(directory.join(path));
        actions.push(volume);
    }
    for name in env.spec.images.keys() {
        if actions
            .iter()
            .any(|a| a["kind"] == "image" && a["name"] == *name)
        {
            continue;
        }
        let mut image = row(
            Keep,
            "image",
            name,
            "image library",
            "shared read-only base image",
        );
        image["read_only"] = json!(true);
        actions.push(image);
    }
}

/// A kept base or host volume can alias a different VM's bundle. Treat
/// even an otherwise valid target as ambiguous in that case.
fn protect_retained_files(config: &Path, vms: &BTreeMap<String, Bundle>, actions: &mut [Value]) {
    let kept = actions
        .iter()
        .filter(|item| item["action"] == "keep")
        .filter_map(|item| item["path"].as_str())
        .map(Path::new)
        .chain(std::iter::once(config))
        .filter_map(|path| fs::canonicalize(path).ok())
        .collect::<BTreeSet<_>>();
    for (id, vm) in vms {
        if fs::canonicalize(&vm.path)
            .is_ok_and(|bundle| kept.iter().any(|path| path.starts_with(&bundle)))
            || vm
                .disks
                .iter()
                .filter_map(|d| d.delete_path.as_ref())
                .any(|path| kept.contains(path))
        {
            for item in actions
                .iter_mut()
                .filter(|a| a["vm_id"] == *id && a["action"] == "delete")
            {
                item["action"] = json!(Unresolved);
                item["breaking"] = json!(false);
                item["reason"] = json!("deleting this VM would remove a retained file");
            }
        }
    }
}

fn cleanup_actions(env: &Environment, actions: &mut Vec<Value>) {
    let owner = stack_id(env);
    for kind in ["controller", "ingress", "dns", "resilience", "oidc"] {
        actions.push(row(
            Delete,
            kind,
            &env.spec.project,
            &owner,
            "remove stack registrations if present",
        ));
    }
    if env
        .spec
        .vms
        .values()
        .any(|vm| vm.roles.iter().any(|role| role == "docker"))
    {
        actions.push(row(
            Delete,
            "docker-context",
            &format!("vzctl-{}", env.spec.project),
            &owner,
            "remove stack context if present",
        ));
    }
    if env.spec.dns.host_resolver {
        actions.push(row(
            Delete,
            "resolver",
            &env.spec.project,
            &owner,
            "remove managed host resolvers if present",
        ));
    }
}
