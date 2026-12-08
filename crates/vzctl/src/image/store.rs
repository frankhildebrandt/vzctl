//! Local image store: alias manifests, pinned tags and bake/seal markers under
//! `images/`, with path-safety checks.
use super::*;
use crate::exit::EXIT_IMAGE_STATE;
use crate::failure::Failure;
use catalog::HashAlgorithm;
use serde_json::{json, Value};
use std::fs;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::{Component, Path, PathBuf};

pub const DEFAULT_IMAGE_TAG: &str = "v1";

pub fn resolve_alias(images_dir: &Path, alias: &str) -> Result<Option<PathBuf>, String> {
    resolve_alias_pulled(images_dir, alias)
}

/// Prefer a tagged sealed image for VM create (`vm create --from <alias>`).
pub fn resolve_alias_for_vm(images_dir: &Path, alias: &str) -> Result<Option<PathBuf>, String> {
    if tagged_seal_ready(images_dir, alias, DEFAULT_IMAGE_TAG)? {
        return resolve_alias_tag(images_dir, alias, DEFAULT_IMAGE_TAG);
    }
    let Some(manifest) = read_alias_manifest(images_dir, alias)? else {
        return Ok(None);
    };
    let Some(tags) = manifest.get("tags").and_then(Value::as_object) else {
        return Ok(None);
    };
    let mut tag_names: Vec<_> = tags.keys().cloned().collect();
    tag_names.sort();
    for tag in tag_names {
        if tag == DEFAULT_IMAGE_TAG {
            continue;
        }
        if tagged_seal_ready(images_dir, alias, &tag)? {
            return resolve_alias_tag(images_dir, alias, &tag);
        }
    }
    Ok(None)
}

/// Resolve the content-addressed pull object for an alias (ignores tags).
pub fn resolve_alias_pulled(images_dir: &Path, alias: &str) -> Result<Option<PathBuf>, String> {
    let Some(manifest) = read_alias_manifest(images_dir, alias)? else {
        return Ok(None);
    };
    let relative = safe_object_path(&manifest).map_err(|error| error.message)?;
    let path = images_dir.join(relative);
    if !path.is_file() {
        return Err(format!(
            "alias {alias} references missing image {}",
            path.display()
        ));
    }
    Ok(Some(path))
}

/// Resolve a tagged sealed (preferred) or baked image path.
pub fn resolve_alias_tag(
    images_dir: &Path,
    alias: &str,
    tag: &str,
) -> Result<Option<PathBuf>, String> {
    if !valid_image_tag(tag) {
        return Err(format!("invalid image tag {tag}"));
    }
    let Some(manifest) = read_alias_manifest(images_dir, alias)? else {
        return Ok(None);
    };
    let Some(entry) = manifest.pointer(&format!("/tags/{tag}")) else {
        return Ok(None);
    };
    if entry.get("sealed") == Some(&Value::Bool(true)) {
        let relative = safe_relative_image_path(entry, &["sealed_image", "path"], "sealed")
            .map_err(|error| error.message)?;
        let path = images_dir.join(relative);
        if !path.is_file() {
            return Err(format!(
                "alias {alias} tag {tag} references missing sealed image {}",
                path.display()
            ));
        }
        return Ok(Some(path));
    }
    if entry.get("baked") == Some(&Value::Bool(true)) {
        let relative = safe_relative_image_path(entry, &["baked_image", "path"], "baked")
            .map_err(|error| error.message)?;
        let path = images_dir.join(relative);
        if !path.is_file() {
            return Err(format!(
                "alias {alias} tag {tag} references missing baked image {}",
                path.display()
            ));
        }
        return Ok(Some(path));
    }
    Ok(None)
}

/// True when `alias`/`tag` already has a sealed raw + seal marker (apply skip path).
pub fn tagged_seal_ready(images_dir: &Path, alias: &str, tag: &str) -> Result<bool, String> {
    if !valid_image_tag(tag) {
        return Err(format!("invalid image tag {tag}"));
    }
    let Some(manifest) = read_alias_manifest(images_dir, alias)? else {
        return Ok(false);
    };
    let Some(entry) = manifest.pointer(&format!("/tags/{tag}")) else {
        return Ok(false);
    };
    if entry.get("sealed") != Some(&Value::Bool(true)) {
        return Ok(false);
    }
    let relative = safe_relative_image_path(entry, &["sealed_image", "path"], "sealed")
        .map_err(|error| error.message)?;
    let path = images_dir.join(&relative);
    if !path.is_file() {
        return Ok(false);
    }
    let marker = entry["sealed_image"]["marker"]
        .as_str()
        .map(PathBuf::from)
        .filter(|marker| marker.is_file());
    Ok(marker.is_some())
}

pub(super) fn read_alias_manifest(images_dir: &Path, alias: &str) -> Result<Option<Value>, String> {
    if !is_safe_alias(alias) {
        return Ok(None);
    }
    let manifest_path = images_dir.join("aliases").join(format!("{alias}.json"));
    if !manifest_path.is_file() {
        return Ok(None);
    }
    let bytes = fs::read(&manifest_path)
        .map_err(|error| format!("cannot read {}: {error}", manifest_path.display()))?;
    let manifest: Value = serde_json::from_slice(&bytes).map_err(|error| {
        format!(
            "invalid alias manifest {}: {error}",
            manifest_path.display()
        )
    })?;
    if manifest["apiVersion"] != "vzctl.dev/image-alias/v1" {
        return Err(format!(
            "unsupported alias manifest {}",
            manifest_path.display()
        ));
    }
    Ok(Some(manifest))
}

/// Seal input materialized for an alias tag.
#[derive(Debug, Eq, PartialEq)]
pub struct SealTarget {
    pub path: PathBuf,
    /// A fresh copy of the baked or pulled image: an older seal marker for
    /// this path describes another file and is stale.
    pub fresh: bool,
}

/// Returns the file `image seal` works on for `alias`/`tag`. A sealed
/// (read-only) product is never overwritten without `force`, even when the
/// alias manifest lost its tag entry; sealing then only repairs metadata.
pub fn prepare_alias_for_seal(
    images_dir: &Path,
    alias: &str,
    tag: &str,
    force: bool,
) -> Result<Option<SealTarget>, String> {
    if !valid_image_tag(tag) {
        return Err(format!("invalid image tag {tag}"));
    }
    let Some(manifest) = read_alias_manifest(images_dir, alias)? else {
        return Ok(None);
    };
    if let Some(entry) = manifest.pointer(&format!("/tags/{tag}")) {
        if entry.get("sealed") == Some(&Value::Bool(true)) && !force {
            return Ok(resolve_alias_tag(images_dir, alias, tag)?
                .map(|path| SealTarget { path, fresh: false }));
        }
    }

    let source = if let Some(entry) = manifest.pointer(&format!("/tags/{tag}")) {
        if entry.get("baked") == Some(&Value::Bool(true)) {
            images_dir.join(
                safe_relative_image_path(entry, &["baked_image", "path"], "baked")
                    .map_err(|error| error.message)?,
            )
        } else {
            images_dir.join(safe_object_path(&manifest).map_err(|error| error.message)?)
        }
    } else {
        images_dir.join(safe_object_path(&manifest).map_err(|error| error.message)?)
    };
    if !source.is_file() {
        return Err(format!(
            "alias {alias} references missing image {}",
            source.display()
        ));
    }
    let canonical = manifest["canonical_alias"]
        .as_str()
        .filter(|value| is_safe_alias(value))
        .ok_or_else(|| "alias manifest has invalid canonical_alias".to_string())?;
    let sealed_directory = images_dir.join("sealed");
    fs::create_dir_all(&sealed_directory)
        .map_err(|error| format!("cannot create {}: {error}", sealed_directory.display()))?;
    let destination = sealed_directory.join(format!("{canonical}@{tag}.raw"));
    if destination.exists() {
        let mut permissions = fs::metadata(&destination)
            .map_err(|error| format!("cannot inspect {}: {error}", destination.display()))?
            .permissions();
        if !force && permissions.mode() & 0o222 == 0 {
            return Ok(Some(SealTarget {
                path: destination,
                fresh: false,
            }));
        }
        permissions.set_mode(0o600);
        fs::set_permissions(&destination, permissions)
            .map_err(|error| format!("cannot make {} writable: {error}", destination.display()))?;
    }
    fs::copy(&source, &destination).map_err(|error| {
        format!(
            "cannot materialize alias {alias} tag {tag} from {} to {}: {error}",
            source.display(),
            destination.display()
        )
    })?;
    let mut permissions = fs::metadata(&destination)
        .map_err(|error| format!("cannot inspect {}: {error}", destination.display()))?
        .permissions();
    permissions.set_mode(0o600);
    fs::set_permissions(&destination, permissions)
        .map_err(|error| format!("cannot make {} writable: {error}", destination.display()))?;
    Ok(Some(SealTarget {
        path: destination,
        fresh: true,
    }))
}

#[derive(Debug, Eq, PartialEq)]
pub struct BakeResult {
    pub requested_alias: String,
    pub canonical_alias: String,
    pub tag: String,
    pub image_path: PathBuf,
    pub agent_version: String,
    pub unchanged: bool,
}

pub fn prepare_alias_for_bake(
    images_dir: &Path,
    alias: &str,
    tag: &str,
    agent_version: &str,
    force: bool,
) -> Result<(PathBuf, Value, PathBuf), String> {
    if !is_safe_alias(alias) {
        return Err(format!("invalid image alias {alias}"));
    }
    if !valid_image_tag(tag) {
        return Err(format!("invalid image tag {tag}"));
    }
    let Some(manifest) = read_alias_manifest(images_dir, alias)? else {
        return Err(format!(
            "alias {alias} not found; run `vzctl image pull {alias}` first"
        ));
    };
    if let Some(entry) = manifest.pointer(&format!("/tags/{tag}")) {
        if entry.get("sealed") == Some(&Value::Bool(true)) {
            let recorded = entry
                .pointer("/baked_image/agent_version")
                .and_then(Value::as_str)
                .unwrap_or("");
            if !force && recorded == agent_version {
                return Err(format!(
                    "alias {alias} tag {tag} is already sealed with guest toolkit {recorded}; rebake with --force or bump guest-agent/VERSION"
                ));
            }
        }
    }
    let canonical = manifest["canonical_alias"]
        .as_str()
        .filter(|value| is_safe_alias(value))
        .ok_or_else(|| "alias manifest has invalid canonical_alias".to_string())?
        .to_string();
    let source = images_dir.join(safe_object_path(&manifest).map_err(|error| error.message)?);
    if !source.is_file() {
        return Err(format!(
            "alias {alias} references missing image {}",
            source.display()
        ));
    }
    let baked_directory = images_dir.join("baked");
    fs::create_dir_all(&baked_directory)
        .map_err(|error| format!("cannot create {}: {error}", baked_directory.display()))?;
    let destination = baked_directory.join(format!("{canonical}@{tag}.raw"));
    if destination.exists() {
        let mut permissions = fs::metadata(&destination)
            .map_err(|error| format!("cannot inspect {}: {error}", destination.display()))?
            .permissions();
        permissions.set_mode(0o600);
        fs::set_permissions(&destination, permissions)
            .map_err(|error| format!("cannot make {} writable: {error}", destination.display()))?;
    }
    fs::copy(&source, &destination)
        .map_err(|error| format!("cannot materialize bake target for {alias}@{tag}: {error}"))?;
    let mut permissions = fs::metadata(&destination)
        .map_err(|error| format!("cannot inspect {}: {error}", destination.display()))?
        .permissions();
    permissions.set_mode(0o600);
    fs::set_permissions(&destination, permissions)
        .map_err(|error| format!("cannot make {} writable: {error}", destination.display()))?;
    let manifest_path = images_dir.join("aliases").join(format!("{alias}.json"));
    Ok((destination, manifest, manifest_path))
}

pub fn mark_aliases_baked(
    images_dir: &Path,
    baked_path: &Path,
    tag: &str,
    agent_version: &str,
) -> Result<(), String> {
    if !valid_image_tag(tag) {
        return Err(format!("invalid image tag {tag}"));
    }
    let aliases_directory = images_dir.join("aliases");
    if !aliases_directory.is_dir() {
        return Ok(());
    }
    let relative_baked = baked_path.strip_prefix(images_dir).map_err(|_| {
        format!(
            "baked image {} is outside {}",
            baked_path.display(),
            images_dir.display()
        )
    })?;
    let expected = relative_baked
        .to_str()
        .ok_or_else(|| "baked path is not UTF-8".to_string())?
        .to_string();
    let digest = hash_file(baked_path, HashAlgorithm::Sha256).map_err(|error| error.message)?;
    for entry in fs::read_dir(&aliases_directory)
        .map_err(|error| format!("cannot read {}: {error}", aliases_directory.display()))?
    {
        let manifest_path = entry
            .map_err(|error| format!("cannot read alias entry: {error}"))?
            .path();
        if manifest_path.extension().and_then(|value| value.to_str()) != Some("json") {
            continue;
        }
        let bytes = fs::read(&manifest_path)
            .map_err(|error| format!("cannot read {}: {error}", manifest_path.display()))?;
        let mut manifest: Value = serde_json::from_slice(&bytes).map_err(|error| {
            format!(
                "invalid alias manifest {}: {error}",
                manifest_path.display()
            )
        })?;
        if manifest["apiVersion"] != "vzctl.dev/image-alias/v1" {
            continue;
        }
        let Some(canonical) = manifest["canonical_alias"]
            .as_str()
            .filter(|value| is_safe_alias(value))
        else {
            continue;
        };
        if format!("baked/{canonical}@{tag}.raw") != expected {
            continue;
        }
        if !manifest.get("tags").map(Value::is_object).unwrap_or(false) {
            manifest["tags"] = json!({});
        }
        if let Some(previous) = manifest.pointer(&format!("/tags/{tag}")) {
            if previous.get("sealed") == Some(&Value::Bool(true)) {
                if let Some(marker) = previous
                    .pointer("/sealed_image/marker")
                    .and_then(Value::as_str)
                {
                    let marker_path = PathBuf::from(marker);
                    let resolved = if marker_path.is_absolute() {
                        marker_path
                    } else {
                        images_dir.join(marker_path)
                    };
                    let _ = fs::remove_file(resolved);
                }
            }
        }
        manifest["tags"][tag] = json!({
            "baked": true,
            "baked_image": {
                "path": relative_baked,
                "format": "raw",
                "sha256": digest,
                "agent_version": agent_version,
            },
        });
        // Convenience mirrors for tools that still read flat fields.
        manifest["baked"] = Value::Bool(true);
        manifest["baked_image"] = manifest["tags"][tag]["baked_image"].clone();
        let any_sealed = manifest["tags"]
            .as_object()
            .map(|tags| {
                tags.values()
                    .any(|entry| entry.get("sealed") == Some(&Value::Bool(true)))
            })
            .unwrap_or(false);
        manifest["sealed"] = Value::Bool(any_sealed);
        if !any_sealed {
            if let Some(object) = manifest.as_object_mut() {
                object.remove("sealed_image");
            }
        }
        write_json_atomic(&manifest_path, &manifest).map_err(|error| error.message)?;
    }
    Ok(())
}

pub fn already_baked(
    images_dir: &Path,
    alias: &str,
    tag: &str,
    agent_version: &str,
) -> Result<Option<BakeResult>, String> {
    if !is_safe_alias(alias) || !valid_image_tag(tag) {
        return Ok(None);
    }
    let Some(manifest) = read_alias_manifest(images_dir, alias)? else {
        return Ok(None);
    };
    let Some(entry) = manifest.pointer(&format!("/tags/{tag}")) else {
        return Ok(None);
    };
    if entry.get("baked") != Some(&Value::Bool(true))
        && entry.get("sealed") != Some(&Value::Bool(true))
    {
        return Ok(None);
    }
    if entry.get("sealed") == Some(&Value::Bool(true)) {
        let recorded = entry
            .pointer("/baked_image/agent_version")
            .and_then(Value::as_str)
            .unwrap_or("");
        if recorded != agent_version {
            return Ok(None);
        }
        let path = images_dir.join(
            safe_relative_image_path(entry, &["sealed_image", "path"], "sealed")
                .map_err(|error| error.message)?,
        );
        if !path.is_file() {
            return Ok(None);
        }
        return Ok(Some(BakeResult {
            requested_alias: alias.to_string(),
            canonical_alias: manifest["canonical_alias"]
                .as_str()
                .unwrap_or(alias)
                .to_string(),
            tag: tag.to_string(),
            image_path: path,
            agent_version: agent_version.to_string(),
            unchanged: true,
        }));
    }
    let recorded = entry
        .pointer("/baked_image/agent_version")
        .and_then(Value::as_str)
        .unwrap_or("");
    if recorded != agent_version {
        return Ok(None);
    }
    let path = images_dir.join(
        safe_relative_image_path(entry, &["baked_image", "path"], "baked")
            .map_err(|error| error.message)?,
    );
    if !path.is_file() {
        return Ok(None);
    }
    Ok(Some(BakeResult {
        requested_alias: alias.to_string(),
        canonical_alias: manifest["canonical_alias"]
            .as_str()
            .unwrap_or(alias)
            .to_string(),
        tag: tag.to_string(),
        image_path: path,
        agent_version: agent_version.to_string(),
        unchanged: true,
    }))
}

/// Update alias manifests for a sealed tagged path.
///
/// When `digest` is `Some`, it is written without hashing the file (idempotent
/// apply path). When `None`, the sealed raw is hashed once.
pub fn mark_aliases_sealed(
    images_dir: &Path,
    sealed_path: &Path,
    marker_path: &Path,
    tag: &str,
    digest: Option<&str>,
) -> Result<(), String> {
    if !valid_image_tag(tag) {
        return Err(format!("invalid image tag {tag}"));
    }
    let aliases_directory = images_dir.join("aliases");
    if !aliases_directory.is_dir() {
        return Ok(());
    }
    let relative_sealed = sealed_path.strip_prefix(images_dir).map_err(|_| {
        format!(
            "sealed image {} is outside {}",
            sealed_path.display(),
            images_dir.display()
        )
    })?;
    let expected = relative_sealed
        .to_str()
        .ok_or_else(|| "sealed path is not UTF-8".to_string())?
        .to_string();
    let digest = match digest {
        Some(value) => value.to_string(),
        None => hash_file(sealed_path, HashAlgorithm::Sha256).map_err(|error| error.message)?,
    };
    for entry in fs::read_dir(&aliases_directory)
        .map_err(|error| format!("cannot read {}: {error}", aliases_directory.display()))?
    {
        let manifest_path = entry
            .map_err(|error| format!("cannot read alias entry: {error}"))?
            .path();
        if manifest_path.extension().and_then(|value| value.to_str()) != Some("json") {
            continue;
        }
        let bytes = fs::read(&manifest_path)
            .map_err(|error| format!("cannot read {}: {error}", manifest_path.display()))?;
        let mut manifest: Value = serde_json::from_slice(&bytes).map_err(|error| {
            format!(
                "invalid alias manifest {}: {error}",
                manifest_path.display()
            )
        })?;
        if manifest["apiVersion"] != "vzctl.dev/image-alias/v1" {
            continue;
        }
        let Some(canonical) = manifest["canonical_alias"]
            .as_str()
            .filter(|value| is_safe_alias(value))
        else {
            continue;
        };
        if format!("sealed/{canonical}@{tag}.raw") != expected {
            continue;
        }
        if !manifest.get("tags").map(Value::is_object).unwrap_or(false) {
            manifest["tags"] = json!({});
        }
        let mut tag_entry = manifest["tags"]
            .get(tag)
            .cloned()
            .unwrap_or_else(|| json!({}));
        tag_entry["sealed"] = Value::Bool(true);
        tag_entry["baked"] = Value::Bool(true);
        tag_entry["sealed_image"] = json!({
            "path": relative_sealed,
            "format": "raw",
            "sha256": digest,
            "marker": marker_path,
        });
        manifest["tags"][tag] = tag_entry;
        manifest["sealed"] = Value::Bool(true);
        manifest["sealed_image"] = manifest["tags"][tag]["sealed_image"].clone();
        write_json_atomic(&manifest_path, &manifest).map_err(|error| error.message)?;
    }
    Ok(())
}

/// Return existing sealed digest for tag without hashing, when present.
pub fn existing_tag_sealed_digest(
    images_dir: &Path,
    alias: &str,
    tag: &str,
) -> Result<Option<String>, String> {
    let Some(manifest) = read_alias_manifest(images_dir, alias)? else {
        return Ok(None);
    };
    Ok(manifest
        .pointer(&format!("/tags/{tag}/sealed_image/sha256"))
        .and_then(Value::as_str)
        .map(str::to_string))
}

pub fn valid_image_tag(tag: &str) -> bool {
    (1..=64).contains(&tag.len())
        && tag.bytes().enumerate().all(|(index, byte)| {
            byte.is_ascii_alphanumeric() || (index > 0 && matches!(byte, b'.' | b'-' | b'_'))
        })
}

pub(super) fn safe_object_path(manifest: &Value) -> Result<PathBuf, Failure> {
    safe_relative_image_path(manifest, &["image", "path"], "objects")
}

pub(super) fn safe_relative_image_path(
    manifest: &Value,
    keys: &[&str],
    required_prefix: &str,
) -> Result<PathBuf, Failure> {
    let mut value = manifest;
    for key in keys {
        value = &value[*key];
    }
    let relative = value.as_str().ok_or_else(|| {
        Failure::new(
            EXIT_IMAGE_STATE,
            format!("alias manifest lacks {}", keys.join(".")),
        )
    })?;
    let path = PathBuf::from(relative);
    let safe = !path.is_absolute()
        && path.starts_with(required_prefix)
        && path
            .components()
            .all(|component| matches!(component, Component::Normal(_)));
    if safe {
        Ok(path)
    } else {
        Err(Failure::new(
            EXIT_IMAGE_STATE,
            "alias manifest contains an unsafe image path",
        ))
    }
}

pub(super) fn is_safe_alias(alias: &str) -> bool {
    !alias.is_empty()
        && alias.chars().all(|character| {
            character.is_ascii_alphanumeric() || matches!(character, '-' | '_' | '.')
        })
}

pub(super) fn state_error(error: io::Error) -> Failure {
    Failure::new(EXIT_IMAGE_STATE, format!("image store: {error}"))
}
