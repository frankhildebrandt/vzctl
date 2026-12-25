//! Pulled upstream bases that boot without bake/seal (`clone_safe` catalog
//! entries). The content-addressed pull object is the read-only base.

use super::catalog::catalog_entry;
use super::store::{read_alias_manifest, safe_object_path};
use crate::storage::canonical_image_path;
use serde_json::Value;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

/// A pulled `objects/<sha256>.raw` with its catalog provenance.
#[derive(Debug, Clone, Eq, PartialEq)]
pub struct UpstreamBase {
    pub alias: String,
    pub path: PathBuf,
    pub sha256: String,
    pub clone_safe: bool,
}

/// Pulled object for `alias`, or `None` when the alias was never pulled.
pub fn pulled_base(images_dir: &Path, alias: &str) -> Result<Option<UpstreamBase>, String> {
    let Some(manifest) = read_alias_manifest(images_dir, alias)? else {
        return Ok(None);
    };
    base_from_manifest(images_dir, &manifest).map(Some)
}

/// Pulled base whose object file is `path`; `None` for any other file.
///
/// Broken manifests of other aliases must not block this one.
pub fn pulled_base_for_object(
    images_dir: &Path,
    path: &Path,
) -> Result<Option<UpstreamBase>, String> {
    let aliases = images_dir.join("aliases");
    let Ok(objects) = canonical_image_path(images_dir, &images_dir.join("objects")) else {
        return Ok(None);
    };
    if !path.starts_with(objects) || !aliases.is_dir() {
        return Ok(None);
    }
    let entries = fs::read_dir(&aliases)
        .map_err(|error| format!("cannot read {}: {error}", aliases.display()))?;
    let mut names = entries
        .filter_map(Result::ok)
        .filter_map(|entry| entry.file_name().into_string().ok())
        .filter_map(|name| name.strip_suffix(".json").map(str::to_string))
        .collect::<Vec<_>>();
    names.sort();
    for alias in names {
        if let Ok(Some(base)) = pulled_base(images_dir, &alias) {
            if base.path == path {
                return Ok(Some(base));
            }
        }
    }
    Ok(None)
}

/// Remove all write bits from a pulled object; bases are never opened writable.
pub fn make_object_read_only(path: &Path) -> Result<(), String> {
    let mut permissions = fs::metadata(path)
        .map_err(|error| format!("cannot inspect {}: {error}", path.display()))?
        .permissions();
    if permissions.mode() & 0o222 == 0 {
        return Ok(());
    }
    permissions.set_mode(permissions.mode() & !0o222);
    fs::set_permissions(path, permissions)
        .map_err(|error| format!("cannot make {} read-only: {error}", path.display()))
}

fn base_from_manifest(images_dir: &Path, manifest: &Value) -> Result<UpstreamBase, String> {
    let alias = manifest["canonical_alias"]
        .as_str()
        .ok_or_else(|| "alias manifest has invalid canonical_alias".to_string())?
        .to_string();
    let relative = safe_object_path(manifest).map_err(|error| error.message)?;
    let path = images_dir.join(relative);
    if !path.is_file() {
        return Err(format!(
            "alias {alias} references missing image {}",
            path.display()
        ));
    }
    let path = canonical_image_path(images_dir, &path)
        .map_err(|error| format!("cannot resolve {}: {error}", path.display()))?;
    Ok(UpstreamBase {
        clone_safe: catalog_entry(&alias).is_some_and(|entry| entry.clone_safe),
        sha256: manifest["image"]["sha256"]
            .as_str()
            .unwrap_or("")
            .to_string(),
        path,
        alias,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn store(name: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!(
            "vzctl-upstream-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        ));
        fs::create_dir_all(root.join("aliases")).unwrap();
        fs::create_dir_all(root.join("objects")).unwrap();
        fs::canonicalize(root).unwrap()
    }

    fn pull(images: &Path, alias: &str, digest: &str) -> PathBuf {
        let object = images.join(format!("objects/{digest}.raw"));
        fs::write(&object, b"raw").unwrap();
        let manifest = json!({
            "apiVersion": "vzctl.dev/image-alias/v1",
            "canonical_alias": alias,
            "image": {"path": format!("objects/{digest}.raw"), "format": "raw", "sha256": digest},
        });
        fs::write(
            images.join(format!("aliases/{alias}.json")),
            manifest.to_string(),
        )
        .unwrap();
        object
    }

    #[test]
    fn resolves_pulled_aliases_with_catalog_clone_safety() {
        let images = store("alias");
        let digest = "a".repeat(64);
        pull(&images, "ubuntu-24.04", &digest);
        pull(&images, "arch-latest", &"b".repeat(64));
        let ubuntu = pulled_base(&images, "ubuntu-24.04").unwrap().unwrap();
        assert!(ubuntu.clone_safe);
        assert_eq!(ubuntu.sha256, digest);
        assert!(
            !pulled_base(&images, "arch-latest")
                .unwrap()
                .unwrap()
                .clone_safe
        );
        assert_eq!(pulled_base(&images, "debian-13").unwrap(), None);
        fs::remove_dir_all(images).unwrap();
    }

    #[test]
    fn maps_object_paths_back_to_their_alias() {
        let images = store("object");
        let object = pull(&images, "debian-13", &"c".repeat(64));
        let base = pulled_base_for_object(&images, &object).unwrap().unwrap();
        assert_eq!(base.alias, "debian-13");
        fs::write(images.join("aliases/arch-latest.json"), "{broken").unwrap();
        let base = pulled_base_for_object(&images, &object).unwrap().unwrap();
        assert_eq!(base.alias, "debian-13");
        let elsewhere = images.join("sealed.raw");
        assert_eq!(pulled_base_for_object(&images, &elsewhere).unwrap(), None);
        fs::remove_dir_all(images).unwrap();
    }

    #[test]
    fn read_only_removes_write_bits() {
        let images = store("ro");
        let object = pull(&images, "ubuntu-24.04", &"d".repeat(64));
        make_object_read_only(&object).unwrap();
        let mode = fs::metadata(&object).unwrap().permissions().mode();
        assert_eq!(mode & 0o222, 0);
        let mut permissions = fs::metadata(&object).unwrap().permissions();
        permissions.set_mode(0o644);
        fs::set_permissions(&object, permissions).unwrap();
        fs::remove_dir_all(images).unwrap();
    }
}
