//! Moving existing disks and the image library to another location. Every
//! file is copied completely, then switched with one rename, then removed at
//! its old place, so an interruption never leaves a VM without its disk.
use super::copy::copy_image;
use super::disks::{disks_in, remove_if_present};
use super::settings::stack_of;
use super::{
    random_suffix, replace_link, storage_failure, unique_sibling, volume, Location, Storage,
    PARTIAL,
};
use crate::exit::{EXIT_STORAGE, EXIT_VM_DISK};
use crate::failure::Failure;
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::ffi::CString;
use std::fs;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{symlink, MetadataExt};
use std::path::{Path, PathBuf};

const RPC_SECONDS: u64 = 10;

impl Storage {
    /// Runtime IDs of all VM bundles.
    pub(super) fn vm_ids(&self) -> Vec<String> {
        let mut ids = crate::reconciler::discover_vm_manifests(&self.state_dir.join("vms"))
            .into_iter()
            .map(|(id, _)| id)
            .collect::<Vec<_>>();
        ids.sort();
        ids
    }

    /// Moves every VM of the stacks that follow the default.
    pub(super) fn move_default_stacks(
        &self,
        target: &Location,
        socket: &Path,
    ) -> Result<Vec<String>, Failure> {
        let pinned = self.settings()?.stacks;
        let stacks = self
            .vm_ids()
            .iter()
            .map(|id| stack_of(id).to_string())
            .filter(|stack| !pinned.contains_key(stack))
            .collect::<BTreeSet<_>>();
        let mut moved = Vec::new();
        for stack in stacks {
            moved.extend(self.move_stack(&stack, target, socket)?);
        }
        Ok(moved)
    }

    /// Moves the VMs of `stack` that are not at `target` yet. Running ones are
    /// shut down first and started again afterwards, also when moving fails.
    pub(super) fn move_stack(
        &self,
        stack: &str,
        target: &Location,
        socket: &Path,
    ) -> Result<Vec<String>, Failure> {
        let ids = self
            .vm_ids()
            .into_iter()
            .filter(|id| stack_of(id) == stack && !self.misplaced_disks(id, target).is_empty())
            .collect::<Vec<_>>();
        if ids.is_empty() {
            return Ok(ids);
        }
        self.require(target, &format!("move {stack}"))?;
        for id in &ids {
            self.require_disks(id)?;
        }
        let disks = ids.iter().flat_map(|id| self.misplaced_disks(id, target));
        self.require_space(target, disks.map(|disk| allocated(&disk)).sum())?;

        let running = active_vms(&ids, socket)?;
        let moved =
            stop_all(&running, socket).and_then(|()| self.move_stopped(&ids, target, socket));
        let restarted = start_all(&running, socket);
        moved.and(restarted)?;
        Ok(ids)
    }

    /// Holds the bundle locks while copying, so no VM can start meanwhile.
    fn move_stopped(
        &self,
        ids: &[String],
        target: &Location,
        socket: &Path,
    ) -> Result<(), Failure> {
        let _locks = ids
            .iter()
            .map(|id| crate::vm::lock_bundle(id))
            .collect::<Result<Vec<_>, _>>()?;
        if let Some(id) = active_vms(ids, socket)?.first() {
            return Err(Failure::new(
                EXIT_STORAGE,
                format!("{id} was started during the move; try again"),
            ));
        }
        ids.iter().try_for_each(|id| self.move_vm(id, target))
    }

    pub(super) fn move_vm(&self, id: &str, target: &Location) -> Result<(), Failure> {
        let base = self
            .manifest_base(id)
            .map(|base| self.base_on(target, &base))
            .transpose()?;
        for disk in self.misplaced_disks(id, target) {
            let reference = base.as_deref().filter(|_| disk.ends_with("disk.raw"));
            let file = self.disk_file(target, id, &disk)?;
            let old = fs::read_link(&disk).ok();
            self.replace_disk(id, &disk, reference, &file)
                .map_err(|error| storage_failure("move", &disk, &error))?;
            if let Some(old) = old {
                remove_if_present(&old).map_err(|error| storage_failure("delete", &old, &error))?;
            }
        }
        Ok(())
    }

    /// Copies `disk` to `file` and switches the bundle over to it.
    fn replace_disk(
        &self,
        id: &str,
        disk: &Path,
        reference: Option<&Path>,
        file: &Path,
    ) -> io::Result<()> {
        let partial = unique_sibling(file)?;
        let mut progress = Progress::new(format!("moving {id}"), fs::metadata(disk)?.len());
        copy_image(disk, reference, &partial, &mut |bytes| progress.add(bytes))
            .and_then(|()| fs::rename(&partial, file))
            .inspect_err(|_| {
                let _ = fs::remove_file(&partial);
            })?;
        if file != disk {
            replace_link(file, disk)?;
        }
        Ok(())
    }

    fn misplaced_disks(&self, id: &str, target: &Location) -> Vec<PathBuf> {
        let mut disks = disks_in(&self.bundle(id));
        disks.retain(|disk| self.location_of(disk) != *target);
        disks
    }

    /// Base image the VM was cloned from, while it still exists.
    fn manifest_base(&self, id: &str) -> Option<PathBuf> {
        let bytes = fs::read(self.bundle(id).join("vm.json")).ok()?;
        let manifest = serde_json::from_slice::<Value>(&bytes).ok()?;
        let base = PathBuf::from(manifest["base"]["path"].as_str()?);
        base.is_file().then_some(base)
    }

    /// Moves `images/`; returns false when it is already at `target`.
    pub(super) fn move_library(&self, target: &Location) -> Result<bool, Failure> {
        let images = self.images_dir();
        let current = self.library_location();
        if current == *target {
            return Ok(false);
        }
        self.require(&current, "move the image library")?;
        self.require(target, "move the image library")?;
        fs::create_dir_all(&images).map_err(|error| storage_failure("create", &images, &error))?;
        self.require_space(target, tree_bytes(&images))?;
        self.replace_library(target)
            .map_err(|error| storage_failure("move", &images, &error))?;
        Ok(true)
    }

    fn replace_library(&self, target: &Location) -> io::Result<()> {
        let images = self.images_dir();
        let old = fs::read_link(&images).ok();
        let copy = match target {
            Location::Internal => unique_sibling(&images)?,
            Location::Volume(_) => self
                .root(target)
                .join(format!("images-{}", random_suffix()?)),
        };
        let mut progress = Progress::new("moving image library".into(), tree_length(&images));
        copy_tree(&images, &copy, &mut |bytes| progress.add(bytes)).inspect_err(|_| {
            let _ = fs::remove_dir_all(&copy);
        })?;
        let replacement = match target {
            Location::Internal => copy,
            Location::Volume(_) => {
                let link = unique_sibling(&images)?;
                symlink(&copy, &link)?;
                link
            }
        };
        swap(&replacement, &images)?;
        // `replacement` now names what `images` was: a directory or a link.
        match old {
            Some(old) => fs::remove_file(&replacement).and_then(|()| fs::remove_dir_all(old)),
            None => fs::remove_dir_all(&replacement),
        }
    }

    fn require_space(&self, target: &Location, needed: u64) -> Result<(), Failure> {
        let root = self.root(target);
        let free =
            volume::free_bytes(&root).map_err(|error| storage_failure("inspect", &root, &error))?;
        if free >= needed {
            return Ok(());
        }
        Err(Failure::new(
            EXIT_VM_DISK,
            format!(
                "not enough space on {}: {} GiB free, {} GiB needed",
                self.name(target),
                free >> 30,
                needed.div_ceil(1 << 30)
            ),
        ))
    }

    /// Removes what an interrupted move left behind. Caller holds the
    /// exclusive storage lock.
    pub(super) fn remove_leftovers(&self, target: &Location) {
        for (directory, depth) in [
            (self.state_dir.clone(), 0),
            (self.volumes_dir(), 0),
            (self.state_dir.join("bases"), 0),
            (self.state_dir.join("vms"), 2),
        ] {
            remove_partials(&directory, depth);
        }
        if *target != Location::Internal {
            remove_partials(&self.root(target), 2);
        }
    }
}

fn remove_partials(directory: &Path, depth: usize) {
    for entry in fs::read_dir(directory).into_iter().flatten().flatten() {
        let path = entry.path();
        let name = entry.file_name().to_string_lossy().into_owned();
        let is_directory = entry.file_type().is_ok_and(|kind| kind.is_dir());
        if name.starts_with('.') && name.ends_with(PARTIAL) {
            let _ = if is_directory {
                fs::remove_dir_all(&path)
            } else {
                fs::remove_file(&path)
            };
        } else if is_directory && depth > 0 {
            remove_partials(&path, depth - 1);
        }
    }
}

/// Copies a directory. A sealed image starts from its baked source, which
/// sorts before it, so the two keep sharing blocks.
fn copy_tree(from: &Path, to: &Path, progress: &mut dyn FnMut(u64)) -> io::Result<()> {
    fs::create_dir_all(to)?;
    let mut entries = fs::read_dir(from)?.collect::<io::Result<Vec<_>>>()?;
    entries.sort_by_key(fs::DirEntry::file_name);
    for entry in entries {
        let (source, target) = (entry.path(), to.join(entry.file_name()));
        let kind = entry.file_type()?;
        if kind.is_dir() {
            copy_tree(&source, &target, progress)?;
        } else if kind.is_symlink() {
            symlink(fs::read_link(&source)?, &target)?;
        } else {
            let baked = to.with_file_name("baked").join(entry.file_name());
            let reference = (to.ends_with("sealed") && baked.is_file()).then_some(baked);
            copy_image(&source, reference.as_deref(), &target, progress)?;
        }
    }
    Ok(())
}

/// Bytes on disk below `path`; clones count fully.
fn tree_bytes(path: &Path) -> u64 {
    tree_sum(path, &allocated)
}

fn tree_length(path: &Path) -> u64 {
    tree_sum(path, &|file| {
        fs::metadata(file).map_or(0, |metadata| metadata.len())
    })
}

fn tree_sum(path: &Path, size: &dyn Fn(&Path) -> u64) -> u64 {
    if !path.is_dir() {
        return size(path);
    }
    let entries = fs::read_dir(path).into_iter().flatten().flatten();
    entries.map(|entry| tree_sum(&entry.path(), size)).sum()
}

fn allocated(path: &Path) -> u64 {
    fs::metadata(path).map_or(0, |metadata| metadata.blocks() * 512)
}

/// Atomically exchanges two directory entries.
#[cfg(target_os = "macos")]
fn swap(left: &Path, right: &Path) -> io::Result<()> {
    let left = CString::new(left.as_os_str().as_bytes())?;
    let right = CString::new(right.as_os_str().as_bytes())?;
    // SAFETY: both pointers come from live, NUL-terminated CStrings.
    match unsafe { libc::renamex_np(left.as_ptr(), right.as_ptr(), libc::RENAME_SWAP) } {
        0 => Ok(()),
        _ => Err(io::Error::last_os_error()),
    }
}

#[cfg(not(target_os = "macos"))]
fn swap(_left: &Path, _right: &Path) -> io::Result<()> {
    Err(io::ErrorKind::Unsupported.into())
}

/// The VMs of `ids` that are starting or running.
fn active_vms(ids: &[String], socket: &Path) -> Result<Vec<String>, Failure> {
    let records = crate::vm::supervisor_rpc_deadline(socket, "vm.list", json!({}), RPC_SECONDS)
        .map_err(|(code, message)| Failure::new(code, message))?;
    let active = records
        .as_array()
        .into_iter()
        .flatten()
        .filter(|record| matches!(record["state"].as_str(), Some("starting" | "running")))
        .filter_map(|record| record["vm_id"].as_str())
        .collect::<BTreeSet<_>>();
    Ok(ids
        .iter()
        .filter(|id| active.contains(id.as_str()))
        .cloned()
        .collect())
}

fn stop_all(ids: &[String], socket: &Path) -> Result<(), Failure> {
    ids.iter().try_for_each(|id| {
        eprintln!("storage: stopping {id}");
        crate::vm::stop_vm(id, true, socket).map(drop)
    })
}

/// Starts every VM and reports the first failure.
fn start_all(ids: &[String], socket: &Path) -> Result<(), Failure> {
    let mut result = Ok(());
    for id in ids {
        eprintln!("storage: starting {id}");
        result = result.and(crate::vm::start_vm(id, socket).map(drop));
    }
    result
}

/// Prints `<label> NN%` lines, which supervisor jobs show as progress.
struct Progress {
    label: String,
    total: u64,
    done: u64,
    shown: u64,
}

impl Progress {
    fn new(label: String, total: u64) -> Self {
        Self {
            label,
            total: total.max(1),
            done: 0,
            shown: 0,
        }
    }

    fn add(&mut self, bytes: u64) {
        self.done += bytes;
        let percent = (self.done * 100 / self.total).min(100);
        if percent > self.shown {
            self.shown = percent;
            eprintln!("storage: {} {percent}%", self.label);
        }
    }
}
