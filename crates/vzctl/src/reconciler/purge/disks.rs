//! Read-only inventory of bundle files. In particular, never call Storage::open:
//! it may relink a volume and thereby change the files selected for deletion.
use super::*;
use crate::storage::{Access, Location, Storage};
use std::os::unix::fs::MetadataExt;

#[derive(Debug, Eq, PartialEq, Serialize)]
pub(super) struct Disk {
    pub name: String,
    pub path: PathBuf,
    pub external: bool,
    pub problem: Option<&'static str>,
    // Identify files without reading a running VM's large, changing disk.
    file: Option<(u64, u64)>,
    pub delete_path: Option<PathBuf>,
}

impl Disk {
    pub fn missing_volume(&self) -> bool {
        self.external && self.problem.is_none() && self.file.is_none()
    }

    fn inspect(
        storage: &Storage,
        bundle: &Path,
        id: &str,
        name: &str,
        base: Option<&Path>,
    ) -> Self {
        let link = bundle.join(name);
        let mut disk = Self {
            name: name.into(),
            path: link.clone(),
            external: link.is_symlink(),
            problem: None,
            file: None,
            delete_path: None,
        };
        let file = if disk.external {
            let Ok(target) = fs::read_link(&link) else {
                return disk.unknown("cannot read external disk link");
            };
            disk.path = target;
            match external_file(storage, &disk.path, id, name) {
                Ok(Some(file)) => file,
                Ok(None) => return disk,
                Err(reason) => return disk.unknown(reason),
            }
        } else {
            link
        };
        let Ok(metadata) = fs::symlink_metadata(&file) else {
            return disk.unknown("disk is missing or inaccessible");
        };
        if !metadata.is_file() || metadata.nlink() != 1 {
            return disk.unknown("disk is not an exclusive regular file");
        }
        let identity = (metadata.dev(), metadata.ino());
        if base
            .and_then(|path| fs::metadata(path).ok())
            .is_some_and(|image| (image.dev(), image.ino()) == identity)
        {
            return disk.unknown("disk is also the read-only base image");
        }
        disk.file = Some(identity);
        if disk.external {
            disk.delete_path = Some(file);
        }
        disk
    }

    fn unknown(mut self, reason: &'static str) -> Self {
        self.problem = Some(reason);
        self
    }
}

/// Only links produced by Storage::disk_file are managed. Even a link below
/// volumes/ might otherwise select a base, another VM, or a path through "..".
fn external_file(
    storage: &Storage,
    target: &Path,
    id: &str,
    name: &str,
) -> Result<Option<PathBuf>, &'static str> {
    const UNKNOWN: &str = "unverified external disk path or owner";
    let volumes = std::path::absolute(crate::state_dir())
        .map_err(|_| UNKNOWN)?
        .join("volumes");
    let relative = target.strip_prefix(&volumes).map_err(|_| UNKNOWN)?;
    let uuid = relative
        .iter()
        .next()
        .and_then(|part| part.to_str())
        .ok_or(UNKNOWN)?;
    let stem = name.strip_suffix(".raw").ok_or(UNKNOWN)?;
    let volume = volumes.join(uuid);
    let prefix = volume.join("disks").join(format!("{id}-{stem}-"));
    let suffix = target
        .to_str()
        .and_then(|p| p.strip_prefix(prefix.to_str()?))
        .and_then(|s| s.strip_suffix(".raw"))
        .ok_or(UNKNOWN)?;
    if !uuid.bytes().any(|b| b.is_ascii_hexdigit())
        || !uuid.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
        || suffix.is_empty()
        || !suffix.bytes().all(|b| b.is_ascii_hexdigit())
        || volumes.is_symlink()
    {
        return Err(UNKNOWN);
    }
    let home = fs::read_link(&volume).map_err(|_| UNKNOWN)?;
    let mount = home.parent().and_then(Path::parent).ok_or(UNKNOWN)?;
    if !home.is_absolute()
        || !home.ends_with(Path::new("vzctl").join(uuid))
        || home
            .components()
            .any(|c| c == std::path::Component::ParentDir)
    {
        return Err(UNKNOWN);
    }
    match storage.access(&Location::Volume(uuid.into())) {
        Access::Missing
            if fs::symlink_metadata(mount)
                .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound) =>
        {
            // A known disconnected volume is never unlinked, even if it
            // returns between confirmation and removal of the local bundle.
            return Ok(None);
        }
        Access::Available => {}
        _ => return Err("cannot verify availability of the external volume"),
    }
    let root = fs::canonicalize(&home).map_err(|_| UNKNOWN)?;
    let file = root.join(target.strip_prefix(&volume).map_err(|_| UNKNOWN)?);
    if root
        != fs::canonicalize(mount)
            .map_err(|_| UNKNOWN)?
            .join("vzctl")
            .join(uuid)
        || fs::canonicalize(&file).as_ref().ok() != Some(&file)
    {
        return Err(UNKNOWN);
    }
    Ok(Some(file))
}

pub(super) fn local_directory(bundle: &Path, id: &str) -> Result<bool, &'static str> {
    const UNKNOWN: &str = "cannot verify bundle directory or manifest";
    let root = crate::state_dir();
    let mut path = root.clone();
    for part in std::iter::once("vms").chain(id.split('/')) {
        path.push(part);
        match fs::symlink_metadata(&path) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(false),
            Ok(meta) if meta.is_dir() => {}
            _ => return Err(UNKNOWN),
        }
    }
    let expected = fs::canonicalize(root)
        .map_err(|_| UNKNOWN)?
        .join("vms")
        .join(id);
    if fs::canonicalize(bundle).as_ref().ok() != Some(&expected) {
        return Err(UNKNOWN);
    }
    Ok(true)
}

pub(super) fn bundle_manifest(bundle: &Path, id: &str) -> Result<Option<Value>, &'static str> {
    const UNKNOWN: &str = "cannot verify bundle manifest";
    if !local_directory(bundle, id)? {
        return Ok(None);
    }
    if !fs::symlink_metadata(bundle.join("vm.json")).is_ok_and(|m| m.is_file()) {
        return Err(UNKNOWN);
    }
    crate::vm::read_manifest(bundle)
        .map(Some)
        .map_err(|_| UNKNOWN)
}

pub(super) fn inspect(
    storage: &Storage,
    bundle: &Path,
    id: &str,
    manifest: &Value,
) -> Result<Vec<Disk>, &'static str> {
    let base = manifest["base"]["path"].as_str().map(Path::new);
    let canonical = fs::canonicalize(bundle).map_err(|_| "cannot resolve bundle")?;
    if base.is_some_and(|path| {
        path.starts_with(bundle)
            || path.starts_with(&canonical)
            || fs::canonicalize(path).is_ok_and(|p| p.starts_with(&canonical))
    }) {
        return Err("bundle contains a base image");
    }
    let mut names = BTreeSet::from(["disk.raw".to_string()]);
    for entry in fs::read_dir(bundle).map_err(|_| "cannot list VM disks")? {
        let path = entry.map_err(|_| "cannot list VM disks")?.path();
        if path
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("raw"))
        {
            let name = path
                .file_name()
                .and_then(|n| n.to_str())
                .ok_or("invalid disk name")?;
            names.insert(name.to_string());
        }
    }
    // The helper uses disk.raw and optional dataDisk.raw. A manifest that
    // points elsewhere is a conflict, never permission to unlink that path.
    let mut disks = Vec::new();
    if let Some(declared) = manifest.get("disks") {
        let declared = declared.as_object().ok_or("invalid disk inventory")?;
        if !declared.contains_key("root")
            || (declared.contains_key("data") && declared.contains_key("dataDisk"))
        {
            return Err("ambiguous disk inventory");
        }
        for (role, data) in declared {
            let data = data.as_object().ok_or("invalid disk description")?;
            let name = match role.as_str() {
                "root" => "disk.raw",
                "data" | "dataDisk" => "dataDisk.raw",
                _ => return Err("unrecognized disk in manifest"),
            };
            names.insert(name.to_string());
            if let Some(raw) = data.get("path") {
                let path = Path::new(raw.as_str().ok_or("invalid disk path")?);
                if path != Path::new(name)
                    && path != bundle.join(name)
                    && path != canonical.join(name)
                {
                    disks.push(Disk {
                        name: name.to_string(),
                        path: path.into(),
                        external: !path.starts_with(bundle),
                        problem: Some("manifest does not name this VM's bundle disk"),
                        file: None,
                        delete_path: None,
                    });
                }
            }
        }
    }
    for name in names {
        let mut disk = Disk::inspect(storage, bundle, id, &name, base);
        if !matches!(name.as_str(), "disk.raw" | "dataDisk.raw") {
            disk = disk.unknown("unrecognized disk in bundle");
        }
        disks.push(disk);
    }
    Ok(disks)
}
