//! Where VM disks and the image library live: the state directory or an
//! external APFS volume.
//!
//! Only disk images move. A bundle under `vms/` keeps its manifest and stays
//! listed while its volume is away; `disk.raw` becomes a link through
//! `volumes/<uuid>`, which points at `<mount>/vzctl/<uuid>`. That directory
//! only exists on the right volume, so a link that resolves is proof enough,
//! and a changed mount point is repaired in one place.
mod access;
mod cli;
mod copy;
mod disks;
mod migrate;
mod report;
mod settings;
#[cfg(test)]
mod tests;
mod volume;

pub(crate) use access::Access;
pub(crate) use cli::command;
pub(crate) use report::doctor_check;
pub(crate) use volume::filesystem_type;

use crate::exit::{EXIT_INVALID_INPUT, EXIT_STORAGE};
use crate::failure::Failure;
use serde::{Deserialize, Serialize};
use std::cell::RefCell;
use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{self, Read};
use std::os::unix::fs::{symlink, OpenOptionsExt};
use std::path::{Path, PathBuf};

const INTERNAL: &str = "internal";

/// The state directory or an external volume, named by its volume UUID.
#[derive(Clone, Debug, Default, Eq, Hash, PartialEq, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub(crate) enum Location {
    #[default]
    Internal,
    Volume(String),
}

impl From<String> for Location {
    fn from(value: String) -> Self {
        if value == INTERNAL {
            Self::Internal
        } else {
            Self::Volume(value)
        }
    }
}

impl From<Location> for String {
    fn from(value: Location) -> Self {
        match value {
            Location::Internal => INTERNAL.into(),
            Location::Volume(uuid) => uuid,
        }
    }
}

pub(crate) struct Storage {
    state_dir: PathBuf,
    /// Locations that did not answer. Asking again for every VM would add up.
    waiting: RefCell<HashSet<Location>>,
}

impl Storage {
    /// Fork checks placement without opening or repairing links to VM disks.
    pub(crate) fn fork_placement(
        state_dir: &Path,
        project: &str,
    ) -> Result<(bool, Location), Failure> {
        let settings = Self::at(state_dir.to_path_buf()).settings()?;
        Ok((settings.stacks.contains_key(project), settings.default))
    }

    /// Storage of `state_dir`, with the links of remounted volumes repaired.
    pub(crate) fn open(state_dir: &Path) -> Self {
        let storage = Self::read_only(state_dir);
        storage.relink_volumes();
        storage
    }

    /// Do not repair links while inspecting the targets of a deletion.
    pub(crate) fn read_only(state_dir: &Path) -> Self {
        Self::at(std::path::absolute(state_dir).unwrap_or_else(|_| state_dir.into()))
    }

    fn at(state_dir: PathBuf) -> Self {
        Self {
            state_dir,
            waiting: RefCell::default(),
        }
    }

    /// Directory holding `disks/`, `bases/` and a moved image library.
    fn root(&self, location: &Location) -> PathBuf {
        match location {
            Location::Internal => self.state_dir.clone(),
            Location::Volume(uuid) => self.volumes_dir().join(uuid),
        }
    }

    fn volumes_dir(&self) -> PathBuf {
        self.state_dir.join("volumes")
    }

    fn images_dir(&self) -> PathBuf {
        self.state_dir.join("images")
    }

    fn bundle(&self, vm_id: &str) -> PathBuf {
        self.state_dir.join("vms").join(vm_id)
    }

    /// Location a bundle file or the image library is linked to.
    fn location_of(&self, path: &Path) -> Location {
        fs::read_link(path)
            .ok()
            .and_then(|target| {
                let uuid = target
                    .strip_prefix(self.volumes_dir())
                    .ok()?
                    .iter()
                    .next()?;
                Some(Location::Volume(uuid.to_str()?.to_string()))
            })
            .unwrap_or_default()
    }

    pub(crate) fn library_location(&self) -> Location {
        self.location_of(&self.images_dir())
    }

    pub(crate) fn access(&self, location: &Location) -> Access {
        if *location == Location::Internal {
            return Access::Available;
        }
        if self.waiting.borrow().contains(location) {
            return Access::Waiting;
        }
        let access = Access::to(&self.root(location));
        if access == Access::Waiting {
            self.waiting.borrow_mut().insert(location.clone());
        }
        access
    }

    /// Name of the volume, also while it is away: its link points at
    /// `/Volumes/<name>/vzctl/<uuid>`.
    fn volume_name(&self, uuid: &str) -> String {
        fs::read_link(self.volumes_dir().join(uuid))
            .ok()
            .and_then(|target| {
                let mount = target.parent()?.parent()?;
                Some(mount.file_name()?.to_string_lossy().into_owned())
            })
            .unwrap_or_else(|| uuid.to_string())
    }

    fn name(&self, location: &Location) -> String {
        match location {
            Location::Internal => "internal storage".into(),
            Location::Volume(uuid) => format!("volume {:?}", self.volume_name(uuid)),
        }
    }

    /// Fails with a message that says what to do when `location` is unusable;
    /// `purpose` completes "connect it to …".
    pub(crate) fn require(&self, location: &Location, purpose: &str) -> Result<(), Failure> {
        match self.access(location).problem(&self.name(location), purpose) {
            None => Ok(()),
            Some(problem) => Err(Failure::new(EXIT_STORAGE, problem)),
        }
    }

    /// Resolves `internal`, or a volume by name, mount point or UUID, and
    /// prepares a mounted volume for vzctl.
    fn select(&self, value: &str) -> Result<Location, Failure> {
        if value == INTERNAL {
            return Ok(Location::Internal);
        }
        let matches = volume::mounted()
            .into_iter()
            .filter(|volume| volume.is_called(value))
            .collect::<Vec<_>>();
        match matches.as_slice() {
            [volume] => self.register(volume),
            [] => Err(Failure::new(
                EXIT_STORAGE,
                format!("volume {value:?} is not connected; see `vzctl storage status`"),
            )),
            _ => Err(Failure::new(
                EXIT_INVALID_INPUT,
                format!("several volumes are named {value:?}; use the UUID"),
            )),
        }
    }

    /// Creates the vzctl directory on `volume` and links it into the state
    /// directory.
    fn register(&self, volume: &volume::Mounted) -> Result<Location, Failure> {
        if let Some(problem) = volume.problem() {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                format!("volume {:?} cannot hold VMs: {problem}", volume.name),
            ));
        }
        let name = format!("volume {:?}", volume.name);
        if let Some(problem) = Access::to(&volume.mount).problem(&name, "use it for VMs") {
            return Err(Failure::new(EXIT_STORAGE, problem));
        }
        let uuid = volume.uuid.clone().unwrap_or_default();
        let home = volume.home(&uuid);
        fs::create_dir_all(home.join("disks"))
            .and_then(|()| fs::create_dir_all(self.volumes_dir()))
            .and_then(|()| replace_link(&home, &self.volumes_dir().join(&uuid)))
            .map_err(|error| storage_failure("prepare", &home, &error))?;
        Ok(Location::Volume(uuid))
    }

    /// Points the links of known volumes at their current mount point.
    fn relink_volumes(&self) {
        let Ok(links) = fs::read_dir(self.volumes_dir()) else {
            return;
        };
        let stale = links
            .flatten()
            .map(|entry| entry.path())
            .filter(|link| link.is_symlink() && !link.exists())
            .collect::<Vec<_>>();
        if stale.is_empty() {
            return;
        }
        let mounted = volume::mounted();
        for link in stale {
            let Some(uuid) = link.file_name().and_then(|name| name.to_str()) else {
                continue;
            };
            let homes = mounted.iter().map(|volume| volume.home(uuid));
            if let Some(home) = homes.into_iter().find(|home| home.is_dir()) {
                let _ = replace_link(&home, &link);
            }
        }
    }

    /// Held while images or new disks are written, so no move runs meanwhile.
    pub(crate) fn lock_shared(&self) -> Result<File, Failure> {
        self.lock(File::try_lock_shared)
    }

    fn lock_exclusive(&self) -> Result<File, Failure> {
        self.lock(File::try_lock)
    }

    fn lock(
        &self,
        acquire: impl FnOnce(&File) -> Result<(), fs::TryLockError>,
    ) -> Result<File, Failure> {
        // VM IDs start alphanumeric, so the name cannot clash with a VM lock.
        let path = self.state_dir.join("vm-locks").join(".storage.lock");
        let file = fs::create_dir_all(self.state_dir.join("vm-locks"))
            .and_then(|()| {
                fs::OpenOptions::new()
                    .read(true)
                    .write(true)
                    .create(true)
                    .truncate(false)
                    .mode(0o600)
                    .custom_flags(libc::O_NOFOLLOW)
                    .open(&path)
            })
            .map_err(|error| storage_failure("open", &path, &error))?;
        acquire(&file).map_err(|_| {
            Failure::new(
                EXIT_STORAGE,
                "storage is busy: a storage move, image job or VM creation is running",
            )
        })?;
        Ok(file)
    }
}

/// Canonical path of an image. Seal markers record it, so images of a moved
/// library keep the path they had below `images/`.
pub(crate) fn canonical_image_path(images_dir: &Path, path: &Path) -> io::Result<PathBuf> {
    let path = fs::canonicalize(path)?;
    let (Some(parent), Some(name)) = (images_dir.parent(), images_dir.file_name()) else {
        return Ok(path);
    };
    let storage = Storage::at(parent.to_path_buf());
    if storage.location_of(images_dir) == Location::Internal {
        return Ok(path);
    }
    let library = fs::canonicalize(images_dir)?;
    match path.strip_prefix(&library) {
        Ok(relative) => Ok(fs::canonicalize(parent)?.join(name).join(relative)),
        Err(_) => Ok(path),
    }
}

fn storage_failure(action: &str, path: &Path, error: &io::Error) -> Failure {
    Failure::new(
        EXIT_STORAGE,
        format!("cannot {action} {}: {error}", path.display()),
    )
}

/// Atomically makes `link` a symlink to `target`, replacing a file or link.
fn replace_link(target: &Path, link: &Path) -> io::Result<()> {
    let temporary = unique_sibling(link)?;
    symlink(target, &temporary)?;
    fs::rename(&temporary, link).inspect_err(|_| {
        let _ = fs::remove_file(&temporary);
    })
}

/// Hidden, unused name next to `path`.
fn unique_sibling(path: &Path) -> io::Result<PathBuf> {
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    Ok(path.with_file_name(format!(".{name}.{}{PARTIAL}", random_suffix()?)))
}

/// Suffix of unfinished files; leftovers are removed before a move.
const PARTIAL: &str = ".partial";

fn random_suffix() -> io::Result<String> {
    let mut bytes = [0_u8; 4];
    File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    Ok(hex::encode(bytes))
}
