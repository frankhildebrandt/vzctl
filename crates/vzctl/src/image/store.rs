//! Local image store: alias manifests, pinned tags and bake/seal markers under
//! `images/`, with path-safety checks.
use super::*;
use crate::exit::EXIT_IMAGE_STATE;
use crate::failure::Failure;
use serde_json::{json, Value};
use std::fs;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::{Component, Path, PathBuf};

pub const DEFAULT_IMAGE_TAG: &str = "v1";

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

/// Read a single manifest snapshot and select the base apply would clone.
/// A locked run cannot repair the store (pull, bake, seal or chmod).
pub(crate) fn stack_base(
    images_dir: &Path,
    alias: &str,
    tag: Option<&str>,
) -> Result<(PathBuf, Value), &'static str> {
    let manifest = read_alias_manifest(images_dir, alias)
        .map_err(|_| "invalid image alias manifest")?
        .ok_or("missing image alias, prepare the local image store first")?;
    let canonical = canonical_alias(&manifest).map_err(|_| "invalid canonical alias")?;
    let path = if let Some(tag) = tag {
        let Some(("sealed", path)) = tagged_product(images_dir, &manifest["tags"][tag])
            .map_err(|_| "invalid sealed image path")?
        else {
            return Err("missing sealed image for the configured tag");
        };
        path
    } else {
        if !is_clone_safe(canonical) {
            return Err("the canonical alias is not clone-safe");
        }
        images_dir.join(safe_object_path(&manifest).map_err(|_| "invalid pull object path")?)
    };
    let path = crate::storage::canonical_image_path(images_dir, &path)
        .map_err(|_| "missing image file")?;
    let directory = if tag.is_some() { "sealed" } else { "objects" };
    let root = crate::storage::canonical_image_path(images_dir, images_dir)
        .map_err(|_| "cannot resolve image store")?;
    if !path.starts_with(root.join(directory)) || !path.is_file() {
        return Err("image is not a regular file in the expected store directory");
    }
    let marker = crate::image_cli::seal_marker_path(images_dir, &path);
    if let Some(tag) = tag {
        let registered = manifest["tags"][tag]["sealed_image"]["marker"]
            .as_str()
            .ok_or("missing seal marker")?;
        let error = "missing or mismatched seal marker";
        if !marker.is_file()
            || marker.canonicalize().map_err(|_| error)?
                != Path::new(registered).canonicalize().map_err(|_| error)?
        {
            return Err("missing or mismatched seal marker");
        }
        let seal = crate::image_cli::read_existing_seal(&marker, &path, canonical.to_string())
            .map_err(|_| "invalid seal marker or writable sealed image")?;
        if seal.image_format != "raw" {
            return Err("sealed base must be raw");
        }
    } else {
        if marker.is_file() {
            return Err("unexpected seal marker for the pull object");
        }
        // vm create normally repairs legacy permissions. A locked apply must
        // not change the object (and its verification stamp) mid-run.
        let metadata = fs::metadata(&path).map_err(|_| "cannot inspect pull object")?;
        if metadata.permissions().mode() & 0o222 != 0 {
            return Err("pull object must be read-only");
        }
    }
    Ok((path, manifest))
}

/// Resolve a tagged sealed (preferred) or baked image path.
pub fn resolve_alias_tag(
    images_dir: &Path,
    alias: &str,
    tag: &str,
) -> Result<Option<PathBuf>, String> {
    require_valid_tag(tag)?;
    let Some(manifest) = read_alias_manifest(images_dir, alias)? else {
        return Ok(None);
    };
    let Some((kind, path)) = tagged_product(images_dir, &manifest["tags"][tag])? else {
        return Ok(None);
    };
    if !path.is_file() {
        return Err(format!(
            "alias {alias} tag {tag} references missing {kind} image {}",
            path.display()
        ));
    }
    Ok(Some(path))
}

/// Kind and path of the most finished product recorded in a tag entry.
fn tagged_product(
    images_dir: &Path,
    entry: &Value,
) -> Result<Option<(&'static str, PathBuf)>, String> {
    let (kind, key) = if entry["sealed"] == true {
        ("sealed", "sealed_image")
    } else if entry["baked"] == true {
        ("baked", "baked_image")
    } else {
        return Ok(None);
    };
    let relative =
        safe_relative_image_path(entry, &[key, "path"], kind).map_err(|error| error.message)?;
    Ok(Some((kind, images_dir.join(relative))))
}

fn require_valid_tag(tag: &str) -> Result<(), String> {
    if valid_image_tag(tag) {
        Ok(())
    } else {
        Err(format!("invalid image tag {tag}"))
    }
}

fn canonical_alias(manifest: &Value) -> Result<&str, String> {
    manifest["canonical_alias"]
        .as_str()
        .filter(|value| is_safe_alias(value))
        .ok_or_else(|| "alias manifest has invalid canonical_alias".to_string())
}

/// Copies an image to a writable work file; copy-on-write when APFS allows it.
fn copy_writable(source: &Path, destination: &Path) -> io::Result<()> {
    match fs::remove_file(destination) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => return Err(error),
        _ => {}
    }
    fs::copy(source, destination)?;
    fs::set_permissions(destination, fs::Permissions::from_mode(0o600))
}

/// True when `alias`/`tag` already has a sealed raw + seal marker (apply skip path).
pub fn tagged_seal_ready(images_dir: &Path, alias: &str, tag: &str) -> Result<bool, String> {
    require_valid_tag(tag)?;
    let Some(manifest) = read_alias_manifest(images_dir, alias)? else {
        return Ok(false);
    };
    let entry = &manifest["tags"][tag];
    let Some(("sealed", path)) = tagged_product(images_dir, entry)? else {
        return Ok(false);
    };
    let marker = entry["sealed_image"]["marker"].as_str();
    Ok(path.is_file() && marker.is_some_and(|marker| Path::new(marker).is_file()))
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

/// Returns the file `image seal` works on for `alias`/`tag`.
///
/// A new bake of the tag replaces its older sealed product. Without a tag entry
/// (the alias manifest lost it) a sealed, read-only product is kept unless
/// `force` is set; sealing then only repairs metadata.
pub fn prepare_alias_for_seal(
    images_dir: &Path,
    alias: &str,
    tag: &str,
    force: bool,
) -> Result<Option<SealTarget>, String> {
    require_valid_tag(tag)?;
    let Some(manifest) = read_alias_manifest(images_dir, alias)? else {
        return Ok(None);
    };
    if manifest["tags"][tag]["sealed"] == true && !force {
        return Ok(resolve_alias_tag(images_dir, alias, tag)?
            .map(|path| SealTarget { path, fresh: false }));
    }
    let baked = manifest["tags"][tag]["baked"] == true;
    let source = images_dir.join(if baked {
        safe_relative_image_path(&manifest["tags"][tag], &["baked_image", "path"], "baked")
            .map_err(|error| error.message)?
    } else {
        safe_object_path(&manifest).map_err(|error| error.message)?
    });
    if !source.is_file() {
        return Err(format!(
            "alias {alias} references missing image {}",
            source.display()
        ));
    }
    let sealed_directory = images_dir.join("sealed");
    fs::create_dir_all(&sealed_directory)
        .map_err(|error| format!("cannot create {}: {error}", sealed_directory.display()))?;
    let destination = sealed_directory.join(format!("{}@{tag}.raw", canonical_alias(&manifest)?));
    let sealed_before =
        fs::metadata(&destination).is_ok_and(|metadata| metadata.permissions().mode() & 0o222 == 0);
    if sealed_before && !baked && !force {
        return Ok(Some(SealTarget {
            path: destination,
            fresh: false,
        }));
    }
    copy_writable(&source, &destination).map_err(|error| {
        format!(
            "cannot materialize alias {alias} tag {tag} from {} to {}: {error}",
            source.display(),
            destination.display()
        )
    })?;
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

/// Unbaked copy of a pulled object and the path its finished bake gets.
#[derive(Debug, Eq, PartialEq)]
pub struct BakeTarget {
    pub canonical_alias: String,
    pub work: PathBuf,
    pub destination: PathBuf,
}

/// Creates the bake work file; the previous bake of the tag stays untouched.
pub fn prepare_alias_for_bake(
    images_dir: &Path,
    alias: &str,
    tag: &str,
    agent_version: &str,
    force: bool,
) -> Result<BakeTarget, String> {
    if !is_safe_alias(alias) {
        return Err(format!("invalid image alias {alias}"));
    }
    require_valid_tag(tag)?;
    let Some(manifest) = read_alias_manifest(images_dir, alias)? else {
        return Err(format!(
            "alias {alias} not found; run `vzctl image pull {alias}` first"
        ));
    };
    let entry = &manifest["tags"][tag];
    if entry["sealed"] == true && !force && entry["baked_image"]["agent_version"] == agent_version {
        return Err(format!(
            "alias {alias} tag {tag} is already sealed with guest toolkit {agent_version}; rebake with --force or bump guest-agent/VERSION"
        ));
    }
    let canonical_alias = canonical_alias(&manifest)?.to_string();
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
    let destination = baked_directory.join(format!("{canonical_alias}@{tag}.raw"));
    let work = destination.with_extension("work.raw");
    copy_writable(&source, &work)
        .map_err(|error| format!("cannot materialize bake target for {alias}@{tag}: {error}"))?;
    Ok(BakeTarget {
        canonical_alias,
        work,
        destination,
    })
}

/// Record a finished bake for `tag` and drop the seal state it replaces.
pub fn mark_aliases_baked(
    images_dir: &Path,
    baked_path: &Path,
    tag: &str,
    agent_version: &str,
) -> Result<(), String> {
    let aliases = tagged_aliases(images_dir, baked_path, "baked", tag)?;
    if aliases.is_empty() {
        return Ok(());
    }
    let digest = sha256_file(baked_path).map_err(|error| error.message)?;
    for (manifest_path, mut manifest) in aliases {
        let previous = &manifest["tags"][tag];
        if previous["sealed"] == true {
            if let Some(marker) = previous["sealed_image"]["marker"].as_str() {
                let _ = fs::remove_file(images_dir.join(marker));
            }
        }
        let baked_image = json!({
            "path": relative_image_path(images_dir, baked_path),
            "format": "raw",
            "sha256": digest,
            "agent_version": agent_version,
        });
        manifest["tags"][tag] = json!({"baked": true, "baked_image": baked_image});
        // Convenience mirrors for tools that still read flat fields.
        manifest["baked"] = Value::Bool(true);
        manifest["baked_image"] = baked_image;
        let any_sealed = any_tag_sealed(&manifest);
        manifest["sealed"] = Value::Bool(any_sealed);
        if let (false, Some(fields)) = (any_sealed, manifest.as_object_mut()) {
            fields.remove("sealed_image");
        }
        write_json_atomic(&manifest_path, &manifest).map_err(|error| error.message)?;
    }
    Ok(())
}

pub(super) fn any_tag_sealed(manifest: &Value) -> bool {
    manifest["tags"]
        .as_object()
        .is_some_and(|tags| tags.values().any(|entry| entry["sealed"] == true))
}

/// Path of an image relative to the store; `None` for images outside of it.
fn relative_image_path<'a>(images_dir: &Path, image_path: &'a Path) -> Option<&'a str> {
    image_path.strip_prefix(images_dir).ok()?.to_str()
}

/// Manifests whose `{kind}/{canonical}@{tag}.raw` is `image_path`.
///
/// Empty for images that do not belong to any alias, such as sealed paths.
fn tagged_aliases(
    images_dir: &Path,
    image_path: &Path,
    kind: &str,
    tag: &str,
) -> Result<Vec<(PathBuf, Value)>, String> {
    require_valid_tag(tag)?;
    let aliases_directory = images_dir.join("aliases");
    let Some(relative) = relative_image_path(images_dir, image_path) else {
        return Ok(Vec::new());
    };
    if !aliases_directory.is_dir() {
        return Ok(Vec::new());
    }
    let mut aliases = Vec::new();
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
        let matches = manifest["apiVersion"] == "vzctl.dev/image-alias/v1"
            && canonical_alias(&manifest)
                .is_ok_and(|canonical| format!("{kind}/{canonical}@{tag}.raw") == relative);
        if !matches {
            continue;
        }
        if !manifest["tags"].is_object() {
            manifest["tags"] = json!({});
        }
        aliases.push((manifest_path, manifest));
    }
    Ok(aliases)
}

/// Existing product of `tag` that already contains guest toolkit `agent_version`.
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
    let entry = &manifest["tags"][tag];
    let Some((_, path)) = tagged_product(images_dir, entry)? else {
        return Ok(None);
    };
    if entry["baked_image"]["agent_version"] != agent_version || !path.is_file() {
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
    let aliases = tagged_aliases(images_dir, sealed_path, "sealed", tag)?;
    if aliases.is_empty() {
        return Ok(());
    }
    let digest = match digest {
        Some(value) => value.to_string(),
        None => sha256_file(sealed_path).map_err(|error| error.message)?,
    };
    for (manifest_path, mut manifest) in aliases {
        let sealed_image = json!({
            "path": relative_image_path(images_dir, sealed_path),
            "format": "raw",
            "sha256": digest,
            "marker": marker_path,
        });
        let entry = &mut manifest["tags"][tag];
        entry["sealed"] = Value::Bool(true);
        entry["baked"] = Value::Bool(true);
        entry["sealed_image"] = sealed_image.clone();
        manifest["sealed"] = Value::Bool(true);
        manifest["sealed_image"] = sealed_image;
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
