//! macOS `/etc/resolver` files for `*.vz.test` and the reverse zones: install,
//! uninstall, ownership checks and atomic writes.
use super::*;
use crate::exit::EXIT_RESOLVER;
use crate::failure::Failure;
use std::collections::BTreeSet;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

pub(super) fn install(
    resolver_dir: &Path,
    scope: &Scope,
    port: u16,
    reverse_zones: &BTreeSet<String>,
) -> Result<(PathBuf, Change), Failure> {
    ensure_resolver_dir(resolver_dir)?;
    let path = resolver_path(resolver_dir, &scope.project);
    let desired = resolver_content(scope, port);
    let forward_change = match read_existing(&path)? {
        None => Change::Installed,
        Some(existing) => {
            ensure_owned(&path, &existing, scope)?;
            if existing == desired {
                Change::Unchanged
            } else {
                Change::Updated
            }
        }
    };

    // Publish the reverse scopes first. An extra forwarding scope is safe if
    // publishing the project scope fails afterwards; the inverse would make
    // host PTR lookups silently bypass vz-edge.
    let reverse_desired = reverse_resolver_content(port);
    let mut reverse_changed = false;
    for zone in reverse_zones {
        let zone_path = resolver_dir.join(zone);
        match read_existing(&zone_path)? {
            None => {
                atomic_write(&zone_path, reverse_desired.as_bytes())
                    .map_err(|error| io_failure("write", &zone_path, error))?;
                reverse_changed = true;
            }
            Some(existing) => {
                ensure_reverse_owned(&zone_path, &existing)?;
                if existing != reverse_desired {
                    atomic_write(&zone_path, reverse_desired.as_bytes())
                        .map_err(|error| io_failure("write", &zone_path, error))?;
                    reverse_changed = true;
                }
            }
        }
    }
    // Migrate off the legacy catch-all: it would keep routing external PTR
    // queries into vz-edge (NXDOMAIN) instead of the regular upstream.
    if !reverse_zones.is_empty() {
        let legacy_path = resolver_dir.join(LEGACY_REVERSE_RESOLVER_DOMAIN);
        if let Some(existing) = read_existing(&legacy_path)? {
            if is_managed_reverse(&existing) {
                remove_regular_file(&legacy_path)?;
                reverse_changed = true;
            }
        }
    }

    if forward_change != Change::Unchanged {
        atomic_write(&path, desired.as_bytes())
            .map_err(|error| io_failure("write", &path, error))?;
    }
    let change = if forward_change == Change::Unchanged && reverse_changed {
        Change::Updated
    } else {
        forward_change
    };
    Ok((path, change))
}

pub(super) fn uninstall(resolver_dir: &Path, scope: &Scope) -> Result<(PathBuf, Change), Failure> {
    let path = resolver_path(resolver_dir, &scope.project);
    let existing = read_existing(&path)?;
    if let Some(content) = existing.as_deref() {
        ensure_owned(&path, content, scope)?;
    }

    let change = if existing.is_some() {
        remove_regular_file(&path)?;
        Change::Removed
    } else {
        Change::Absent
    };
    // Reverse scopes are shared across projects; drop them (scoped zones and
    // the legacy catch-all) only when the last managed project resolver is gone.
    if !has_other_managed_resolver(resolver_dir, &path)? {
        for zone_path in managed_reverse_resolvers(resolver_dir)? {
            remove_regular_file(&zone_path)?;
        }
    }
    Ok((path, change))
}

/// Managed reverse-scope resolver files (scoped zones plus the legacy
/// catch-all). Foreign files and non-regular entries are never touched.
fn managed_reverse_resolvers(resolver_dir: &Path) -> Result<Vec<PathBuf>, Failure> {
    let entries = match fs::read_dir(resolver_dir) {
        Ok(entries) => entries,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(io_failure("read directory", resolver_dir, error)),
    };
    let mut managed = Vec::new();
    for entry in entries {
        let entry = entry.map_err(|error| io_failure("read directory", resolver_dir, error))?;
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|value| value.to_str()) else {
            continue;
        };
        if name != LEGACY_REVERSE_RESOLVER_DOMAIN
            && !name.ends_with(&format!(".{LEGACY_REVERSE_RESOLVER_DOMAIN}"))
        {
            continue;
        }
        match fs::symlink_metadata(&path) {
            Ok(metadata) if metadata.file_type().is_file() => {}
            _ => continue,
        }
        if let Some(content) = read_existing(&path)? {
            if is_managed_reverse(&content) {
                managed.push(path);
            }
        }
    }
    managed.sort();
    Ok(managed)
}

fn remove_regular_file(path: &Path) -> Result<(), Failure> {
    let before = fs::symlink_metadata(path).map_err(|error| io_failure("inspect", path, error))?;
    let after = fs::symlink_metadata(path).map_err(|error| io_failure("inspect", path, error))?;
    if before.dev() != after.dev() || before.ino() != after.ino() || !after.file_type().is_file() {
        return Err(Failure::new(
            EXIT_RESOLVER,
            format!(
                "resolver changed during cleanup; refusing to remove {}",
                path.display()
            ),
        ));
    }
    fs::remove_file(path).map_err(|error| io_failure("remove", path, error))
}

fn ensure_resolver_dir(path: &Path) -> Result<(), Failure> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.file_type().is_symlink() => Err(Failure::new(
            EXIT_RESOLVER,
            format!(
                "resolver directory must not be a symlink: {}",
                path.display()
            ),
        )),
        Ok(metadata) if !metadata.is_dir() => Err(Failure::new(
            EXIT_RESOLVER,
            format!("resolver path is not a directory: {}", path.display()),
        )),
        Ok(_) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            fs::create_dir(path).map_err(|error| io_failure("create directory", path, error))?;
            fs::set_permissions(path, fs::Permissions::from_mode(0o755))
                .map_err(|error| io_failure("set permissions on", path, error))
        }
        Err(error) => Err(io_failure("inspect", path, error)),
    }
}

pub(super) fn read_existing(path: &Path) -> Result<Option<String>, Failure> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(io_failure("inspect", path, error)),
    };
    if !metadata.file_type().is_file() {
        return Err(Failure::new(
            EXIT_RESOLVER,
            format!("resolver target is not a regular file: {}", path.display()),
        ));
    }
    fs::read_to_string(path)
        .map(Some)
        .map_err(|error| io_failure("read", path, error))
}

fn ensure_owned(path: &Path, content: &str, scope: &Scope) -> Result<(), Failure> {
    let project_marker = format!("# project: {}", scope.project);
    let owner_marker = format!("# owner: {}", scope.owner);
    if content.lines().any(|line| line == MANAGED_MARKER)
        && content.lines().any(|line| line == project_marker)
        && content.lines().any(|line| line == owner_marker)
    {
        Ok(())
    } else {
        Err(Failure::new(
            EXIT_RESOLVER,
            format!(
                "resolver collision at {}; file is not owned by this project/config",
                path.display()
            ),
        ))
    }
}

fn is_managed_reverse(content: &str) -> bool {
    content.lines().any(|line| line == MANAGED_MARKER)
        && content.lines().any(|line| line == REVERSE_SCOPE_MARKER)
}

fn ensure_reverse_owned(path: &Path, content: &str) -> Result<(), Failure> {
    if is_managed_reverse(content) {
        Ok(())
    } else {
        Err(Failure::new(
            EXIT_RESOLVER,
            format!(
                "resolver collision at {}; reverse scope is not managed by vzctl",
                path.display()
            ),
        ))
    }
}

fn has_other_managed_resolver(resolver_dir: &Path, current: &Path) -> Result<bool, Failure> {
    let entries = match fs::read_dir(resolver_dir) {
        Ok(entries) => entries,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(io_failure("read directory", resolver_dir, error)),
    };
    for entry in entries {
        let entry = entry.map_err(|error| io_failure("read directory", resolver_dir, error))?;
        let path = entry.path();
        if path == current {
            continue;
        }
        let Some(name) = path.file_name().and_then(|value| value.to_str()) else {
            continue;
        };
        if !name.ends_with(".vz.test") {
            continue;
        }
        if let Some(content) = read_existing(&path)? {
            if content.lines().any(|line| line == MANAGED_MARKER)
                && content.lines().any(|line| line.starts_with("# project: "))
            {
                return Ok(true);
            }
        }
    }
    Ok(false)
}

pub(super) fn resolver_path(resolver_dir: &Path, project: &str) -> PathBuf {
    resolver_dir.join(format!("{project}.vz.test"))
}

fn resolver_content(scope: &Scope, port: u16) -> String {
    format!(
        "{MANAGED_MARKER}\n# project: {}\n# owner: {}\nnameserver 127.0.0.1\nport {port}\n",
        scope.project, scope.owner
    )
}

pub(super) fn reverse_resolver_content(port: u16) -> String {
    format!("{MANAGED_MARKER}\n{REVERSE_SCOPE_MARKER}\nnameserver 127.0.0.1\nport {port}\n")
}

pub(super) fn atomic_write(path: &Path, content: &[u8]) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "resolver has no parent"))?;
    let file_name = path
        .file_name()
        .and_then(|value| value.to_str())
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "invalid resolver filename"))?;
    let mut last_error = None;
    for attempt in 0..100 {
        let temporary = parent.join(format!(".{file_name}.tmp-{}-{attempt}", std::process::id()));
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&temporary)
        {
            Ok(mut file) => {
                let result = publish_temporary(&mut file, &temporary, path, content);
                if result.is_err() {
                    let _ = fs::remove_file(&temporary);
                }
                return result;
            }
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => last_error = Some(error),
            Err(error) => return Err(error),
        }
    }
    Err(last_error.unwrap_or_else(|| io::Error::new(io::ErrorKind::AlreadyExists, "no temp name")))
}

fn publish_temporary(
    file: &mut File,
    temporary: &Path,
    destination: &Path,
    content: &[u8],
) -> io::Result<()> {
    file.write_all(content)?;
    file.sync_all()?;
    file.set_permissions(fs::Permissions::from_mode(0o644))?;
    fs::rename(temporary, destination)?;
    File::open(
        destination
            .parent()
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "no parent"))?,
    )?
    .sync_all()
}
