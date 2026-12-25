//! Autosizing on the host: samples of the running VM go to `sizing.json`;
//! the learned size is applied to the stopped VM before its next start
//! (CPUs and memory are fixed while it runs, the disk only grows).
use super::host::vm_id;
use super::settings::{Settings, Size};
use super::sizing::{self, Record, Sample};
use super::{guest, state_file};
use crate::exit::EXIT_VM_DISK;
use crate::failure::Failure;
use serde_json::Value;
use std::fs;
use std::path::{Path, PathBuf};
use time::OffsetDateTime;

const GIB: u64 = 1024 * 1024 * 1024;

fn path(state_dir: &Path) -> PathBuf {
    state_file::path(state_dir, "sizing.json")
}

pub(crate) fn load(state_dir: &Path) -> Record {
    state_file::read(&path(state_dir))
}

/// The size the VM was created or last resized with, from its manifest.
pub(crate) fn active(manifest: &Value) -> Option<Size> {
    Some(Size {
        cpus: u32::try_from(manifest["resources"]["cpus"].as_u64()?).ok()?,
        memory_mib: manifest["resources"]["memory_mib"].as_u64()?,
        disk_gib: manifest["disks"]["root"]["size_gib"].as_u64()?,
    })
}

/// The learned size when it differs from `active`.
pub(super) fn target(settings: &Settings, active: Size, record: &Record) -> Option<Size> {
    Some(sizing::recommend(settings, active, record).size).filter(|size| *size != active)
}

/// Records one sample of the running VM; `stats` is this run's
/// `vm.agent.stats`. Busy cores come from the CPU percent, else from load1.
pub(super) fn sample(
    state_dir: &Path,
    stats: &Value,
    cpus: u32,
    now: OffsetDateTime,
) -> Result<(), Failure> {
    let Some(memory_mib) = stats["memory"]["used_mib"].as_u64() else {
        return Ok(()); // The agent did not answer; nothing to learn this run.
    };
    let cores = stats["cpu"]["percent"]
        .as_f64()
        .map(|percent| percent / 100.0 * f64::from(cpus))
        .or_else(|| stats["load1"].as_f64())
        .unwrap_or_default();
    let (disk_used_percent, oom_kills) = guest::usage(state_dir)?;
    let sample = Sample {
        memory_mib,
        memory_total_mib: stats["memory"]["total_mib"].as_u64().unwrap_or(memory_mib),
        cores,
        disk_used_percent,
        oom_kills,
    };
    let day = now.date().to_string();
    state_file::update(&path(state_dir), |record: &mut Record| {
        sizing::record(record, &sample, &day)
    })
    .map_err(|message| Failure::new(EXIT_VM_DISK, message))
}

/// Resizes the stopped VM from `active` to `target`; the guest grows its
/// root filesystem on boot (cloud-init growpart). Clears the OOM mark, since
/// the next start runs with the raised memory.
pub(super) fn apply(state_dir: &Path, active: Size, target: Size) -> Result<(), Failure> {
    eprintln!(
        "default Docker VM: resizing {} to {} vCPU, {}MiB, {}G",
        vm_id(),
        target.cpus,
        target.memory_mib,
        target.disk_gib
    );
    let id = vm_id();
    if (target.cpus, target.memory_mib) != (active.cpus, active.memory_mib) {
        crate::vm::modify_vm(
            &id,
            Some(target.cpus),
            Some(target.memory_mib),
            None,
            &state_dir.join("vz.sock"),
        )?;
    }
    if target.disk_gib > active.disk_gib {
        grow_disk(state_dir, target.disk_gib)?;
    }
    state_file::update(&path(state_dir), |record: &mut Record| {
        record.oom_since_start = false
    })
    .map_err(|message| Failure::new(EXIT_VM_DISK, message))
}

/// Extends the sparse root disk to `gib` and records it in the manifest.
fn grow_disk(state_dir: &Path, gib: u64) -> Result<(), Failure> {
    let id = vm_id();
    let _lock = crate::vm::lock_bundle(&id)?;
    let manifest_path = state_dir.join("vms").join(&id).join("vm.json");
    let disk_error = |error: std::io::Error| {
        Failure::new(
            EXIT_VM_DISK,
            format!("cannot grow the disk of {id}: {error}"),
        )
    };
    let mut manifest: Value = serde_json::from_slice(
        &fs::read(&manifest_path).map_err(disk_error)?,
    )
    .map_err(|error| Failure::new(EXIT_VM_DISK, format!("invalid manifest of {id}: {error}")))?;
    let disk = manifest["disks"]["root"]["path"]
        .as_str()
        .map(PathBuf::from)
        .ok_or_else(|| {
            Failure::new(EXIT_VM_DISK, format!("manifest of {id} names no root disk"))
        })?;
    fs::OpenOptions::new()
        .write(true)
        .open(&disk)
        .and_then(|file| file.set_len(gib * GIB))
        .map_err(disk_error)?;
    manifest["disks"]["root"]["size_gib"] = gib.into();
    let text = serde_json::to_string_pretty(&manifest).expect("manifest serializes");
    crate::config::write_durable(&manifest_path, format!("{text}\n").as_bytes())
        .map_err(|message| Failure::new(EXIT_VM_DISK, message))
}
