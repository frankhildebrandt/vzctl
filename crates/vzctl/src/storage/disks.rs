//! Root disks of VM bundles: created on, linked to and removed from the
//! location of their stack.
use super::copy::copy_image;
use super::settings::stack_of;
use super::{random_suffix, storage_failure, unique_sibling, Access, Location, Storage, PARTIAL};
use crate::failure::Failure;
use serde_json::{json, Value};
use std::fs;
use std::io::{self, ErrorKind};
use std::os::unix::fs::{symlink, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

/// Where a new root disk is cloned.
pub(crate) struct DiskSlot {
    /// The base image, or its copy on the volume of the disk.
    pub(crate) base: PathBuf,
    /// File to create; the bundle path links to it when they differ.
    pub(crate) file: PathBuf,
}

impl Storage {
    /// Fails when new disks of `vm_id` or the image library are out of reach.
    pub(crate) fn require_for_create(&self, vm_id: &str) -> Result<(), Failure> {
        let purpose = format!("create {vm_id}");
        self.require(self.settings()?.location(stack_of(vm_id)), &purpose)?;
        self.require(&self.library_location(), &purpose)
    }

    /// Reserves the root disk of a new VM on the volume of its stack.
    pub(crate) fn disk_slot(
        &self,
        vm_id: &str,
        base: &Path,
        bundle_disk: &Path,
    ) -> Result<DiskSlot, Failure> {
        let location = self.settings()?.location(stack_of(vm_id)).clone();
        if location == Location::Internal && self.library_location() == Location::Internal {
            return Ok(DiskSlot {
                base: base.to_path_buf(),
                file: bundle_disk.to_path_buf(),
            });
        }
        let base = self.base_on(&location, base)?;
        let file = self.disk_file(&location, vm_id, bundle_disk)?;
        if file != bundle_disk {
            symlink(&file, bundle_disk)
                .map_err(|error| storage_failure("link", bundle_disk, &error))?;
        }
        Ok(DiskSlot { base, file })
    }

    /// File that holds `bundle_disk` at `location`. The random part keeps
    /// disks of other Macs and of deleted VMs apart.
    pub(super) fn disk_file(
        &self,
        location: &Location,
        vm_id: &str,
        bundle_disk: &Path,
    ) -> Result<PathBuf, Failure> {
        if *location == Location::Internal {
            return Ok(bundle_disk.to_path_buf());
        }
        let suffix = random_suffix()
            .map_err(|error| storage_failure("name a disk for", bundle_disk, &error))?;
        let stem = bundle_disk
            .file_stem()
            .unwrap_or_default()
            .to_string_lossy();
        let file = self
            .root(location)
            .join("disks")
            .join(format!("{vm_id}-{stem}-{suffix}.raw"));
        let directory = file.parent().unwrap_or(&file);
        fs::create_dir_all(directory)
            .map_err(|error| storage_failure("create", directory, &error))?;
        Ok(file)
    }

    /// `base` itself when it already shares a volume with `location`, else a
    /// read-only copy there. Size and modification time name the copy, so a
    /// re-sealed image gets a new one.
    pub(super) fn base_on(&self, location: &Location, base: &Path) -> Result<PathBuf, Failure> {
        let root = self.root(location);
        self.shared_base(&root, base)
            .map_err(|error| storage_failure("copy base image", base, &error))
    }

    fn shared_base(&self, root: &Path, base: &Path) -> io::Result<PathBuf> {
        let metadata = fs::metadata(base)?;
        if metadata.dev() == fs::metadata(root)?.dev() {
            return Ok(base.to_path_buf());
        }
        let modified = metadata
            .modified()?
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let stem = base.file_stem().unwrap_or_default().to_string_lossy();
        let directory = root.join("bases");
        let copy = directory.join(format!("{stem}-{}-{modified}.raw", metadata.len()));
        if copy.is_file() {
            return Ok(copy);
        }
        eprintln!("storage: copying base image {stem}");
        fs::create_dir_all(&directory)?;
        let partial = unique_sibling(&copy)?;
        copy_image(base, None, &partial, &mut |_| {})
            .and_then(|()| fs::set_permissions(&partial, fs::Permissions::from_mode(0o400)))
            .and_then(|()| fs::rename(&partial, &copy))
            .inspect_err(|_| {
                let _ = fs::remove_file(&partial);
            })?;
        Ok(copy)
    }

    /// Deletes a bundle and its disks. A disk on a volume that is away stops
    /// the deletion unless `abandon` is set; the abandoned links' targets are
    /// returned.
    pub(crate) fn remove_bundle(
        &self,
        bundle: &Path,
        abandon: bool,
    ) -> Result<Vec<PathBuf>, Failure> {
        let mut abandoned = Vec::new();
        let mut external = Vec::new();
        for disk in disks_in(bundle) {
            let location = self.location_of(&disk);
            if location == Location::Internal {
                continue;
            }
            let file = fs::read_link(&disk)
                .map_err(|error| storage_failure("read link", &disk, &error))?;
            match self.require(&location, &format!("delete {}", bundle.display())) {
                Ok(()) => external.push(file),
                Err(_) if abandon => abandoned.push(file),
                Err(failure) => return Err(failure),
            }
        }
        Self::remove_confirmed_bundle(bundle, &external)?;
        Ok(abandoned)
    }

    /// Use only the external files checked by the caller. A fresh directory
    /// scan could expand the deletion set, e.g. after a volume reconnects.
    pub(crate) fn remove_confirmed_bundle(
        bundle: &Path,
        external: &[PathBuf],
    ) -> Result<(), Failure> {
        for file in external {
            remove_if_present(file).map_err(|error| storage_failure("delete", file, &error))?;
        }
        fs::remove_dir_all(bundle).map_err(|error| storage_failure("delete", bundle, &error))
    }

    /// Fails when a disk of `vm_id` is out of reach.
    pub(crate) fn require_disks(&self, vm_id: &str) -> Result<(), Failure> {
        self.require(&self.vm_location(vm_id), &format!("use {vm_id}"))
    }

    /// Fails when `vm_id` can neither run from its disks nor be created.
    pub(crate) fn require_for_up(&self, vm_id: &str) -> Result<(), Failure> {
        if self.bundle(vm_id).exists() {
            self.require_disks(vm_id)
        } else {
            self.require_for_create(vm_id)
        }
    }

    /// Location of the VM's disks; the first external one when they are mixed.
    pub(super) fn vm_location(&self, vm_id: &str) -> Location {
        disks_in(&self.bundle(vm_id))
            .iter()
            .map(|disk| self.location_of(disk))
            .find(|location| *location != Location::Internal)
            .unwrap_or_default()
    }

    /// `storage` object of one VM in `vm list`, `vm inspect` and `stack status`.
    pub(crate) fn describe_vm(&self, vm_id: &str) -> Value {
        self.describe(&self.vm_location(vm_id))
    }

    pub(super) fn describe(&self, location: &Location) -> Value {
        match location {
            Location::Internal => json!({
                "location": "internal", "state": Access::Available.as_str(),
            }),
            Location::Volume(uuid) => json!({
                "location": uuid,
                "volume": self.volume_name(uuid),
                "state": self.access(location).as_str(),
            }),
        }
    }

    /// Removes base copies nothing on `location` needs any more: linked clones
    /// keep their blocks, so only future clones would use them.
    pub(super) fn drop_unused_bases(&self, location: &Location) {
        let root = self.root(location);
        let unused = match location {
            Location::Internal => self.library_location() == Location::Internal,
            Location::Volume(_) => !holds_files(&root.join("disks")),
        };
        if unused {
            let _ = fs::remove_dir_all(root.join("bases"));
        }
    }
}

/// Disk images of a bundle (`disk.raw`, `dataDisk.raw`), files or links.
pub(super) fn disks_in(bundle: &Path) -> Vec<PathBuf> {
    let mut disks = fs::read_dir(bundle)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.extension().is_some_and(|extension| extension == "raw"))
        .collect::<Vec<_>>();
    disks.sort();
    disks
}

pub(super) fn remove_if_present(path: &Path) -> io::Result<()> {
    match fs::remove_file(path) {
        Err(error) if error.kind() != ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

/// True when `directory` holds a finished file at any depth.
fn holds_files(directory: &Path) -> bool {
    fs::read_dir(directory)
        .into_iter()
        .flatten()
        .flatten()
        .any(|entry| {
            let path = entry.path();
            if path.is_dir() {
                holds_files(&path)
            } else {
                path.extension() != Some(PARTIAL.trim_start_matches('.').as_ref())
            }
        })
}
