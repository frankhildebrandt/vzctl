//! `vzctl storage status`: volumes, default, image library and VM placement.
use super::settings::stack_of;
use super::{volume, Access, Location, Storage};
use crate::failure::Failure;
use crate::{Check, CheckStatus};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

/// `storage.volumes`: warns while a volume that holds VMs or images is away.
pub(crate) fn doctor_check(state_dir: &Path) -> Check {
    let storage = Storage::open(state_dir);
    let mut unusable = BTreeMap::<String, Vec<String>>::new();
    let library = ("image library".to_string(), storage.library_location());
    let vms = storage.vm_ids().into_iter().map(|id| {
        let location = storage.vm_location(&id);
        (id, location)
    });
    for (what, location) in vms.chain([library]) {
        let access = storage.access(&location);
        if access != Access::Available {
            let volume = format!("{} is {}", storage.name(&location), access.as_str());
            unusable.entry(volume).or_default().push(what);
        }
    }
    let details = json!({ "unusable": unusable });
    if unusable.is_empty() {
        let message = "all VM disks and images are within reach";
        return Check::new("storage.volumes", CheckStatus::Ok, message, details);
    }
    let problems = unusable
        .iter()
        .map(|(volume, users)| format!("{volume} (needed by {})", users.join(", ")))
        .collect::<Vec<_>>();
    Check::new(
        "storage.volumes",
        CheckStatus::Warn,
        problems.join("; "),
        details,
    )
}

impl Storage {
    pub(super) fn status(&self) -> Result<Value, Failure> {
        let settings = self.settings()?;
        let mut stacks = settings
            .stacks
            .keys()
            .map(|stack| (stack.clone(), Vec::new()))
            .collect::<BTreeMap<_, _>>();
        for id in self.vm_ids() {
            let vm = json!({ "id": id, "storage": self.describe_vm(&id) });
            stacks
                .entry(stack_of(&id).to_string())
                .or_default()
                .push(vm);
        }
        let stacks = stacks
            .into_iter()
            .map(|(name, vms)| {
                let choice = settings.stacks.get(&name).cloned().map(String::from);
                json!({
                    "name": name,
                    "choice": choice.unwrap_or_else(|| "default".into()),
                    "vms": vms,
                })
            })
            .collect::<Vec<_>>();
        Ok(json!({
            "default": self.describe(&settings.default),
            "library": self.describe(&self.library_location()),
            "volumes": self.volumes(),
            "stacks": stacks,
        }))
    }

    /// Mounted volumes plus known ones that are away.
    fn volumes(&self) -> Vec<Value> {
        let mounted = volume::mounted();
        let mut volumes = mounted
            .iter()
            .map(|volume| self.mounted_volume(volume))
            .collect::<Vec<_>>();
        for location in self.known_volumes() {
            let uuid = String::from(location);
            if !mounted
                .iter()
                .any(|volume| volume.uuid.as_deref() == Some(&uuid))
            {
                volumes.push(json!({
                    "uuid": uuid,
                    "name": self.volume_name(&uuid),
                    "state": Access::Missing.as_str(),
                    "usable": false,
                }));
            }
        }
        volumes
    }

    /// Volumes that hold or held vzctl data.
    pub(super) fn known_volumes(&self) -> Vec<Location> {
        let links = fs::read_dir(self.volumes_dir())
            .into_iter()
            .flatten()
            .flatten();
        links
            .filter_map(|link| link.file_name().into_string().ok())
            .filter(|name| !name.starts_with('.'))
            .map(Location::Volume)
            .collect()
    }

    fn mounted_volume(&self, volume: &volume::Mounted) -> Value {
        let known = volume.uuid.clone().map(Location::Volume);
        let access = known
            .filter(|location| self.root(location).is_symlink())
            .map_or(Access::Available, |location| self.access(&location));
        json!({
            "uuid": volume.uuid,
            "name": volume.name,
            "mount": volume.mount,
            "filesystem": volume.filesystem,
            "state": access.as_str(),
            "usable": volume.problem().is_none(),
            "problem": volume.problem(),
            "free_bytes": volume.free_bytes,
            "total_bytes": volume.total_bytes,
        })
    }
}
