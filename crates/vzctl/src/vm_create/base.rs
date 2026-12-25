//! Base image selection for `vm create`: a sealed image, or a pulled
//! clone-safe upstream image that installs the agent on first boot.

use crate::image_cli::{read_existing_seal, resolve_vm_image_input, seal_marker_path};
use crate::*;

/// Read-only base of a VM's linked root clone.
#[derive(Debug)]
pub(crate) enum BaseImage {
    /// Baked and sealed image with a seal marker.
    Sealed(ImageSealResult),
    /// Unmodified upstream pull object (`objects/<sha256>.raw`).
    Upstream(image::UpstreamBase),
}

impl BaseImage {
    /// Path of the base file that is cloned for the root disk.
    pub(crate) fn path(&self) -> &Path {
        match self {
            Self::Sealed(sealed) => &sealed.source_path,
            Self::Upstream(upstream) => &upstream.path,
        }
    }

    /// True when the agent must be installed from the NoCloud seed.
    pub(crate) fn needs_agent_payload(&self) -> bool {
        matches!(self, Self::Upstream(_))
    }

    /// `image` object of the vm.create JSON contract.
    pub(crate) fn image_json(&self) -> Value {
        match self {
            Self::Sealed(sealed) => json!({
                "source": "sealed",
                "name": sealed.name,
                "path": sealed.source_path,
                "marker": sealed.marker_path,
                "read_only": true,
            }),
            Self::Upstream(upstream) => json!({
                "source": "upstream",
                "name": upstream.alias,
                "alias": upstream.alias,
                "sha256": upstream.sha256,
                "path": upstream.path,
                "marker": Value::Null,
                "read_only": true,
            }),
        }
    }
}

/// Resolve `--from` to a sealed image or a pulled clone-safe upstream image.
///
/// Sealed tags win for aliases. A pulled object that is not clone-safe fails
/// with a hint to bake and seal it.
pub(crate) fn resolve_base_image(from: &str, images_dir: &Path) -> Result<BaseImage, Failure> {
    let path = resolve_vm_image_input(from, images_dir)?;
    let path = crate::storage::canonical_image_path(images_dir, &path).map_err(|error| {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("cannot resolve image {}: {error}", path.display()),
        )
    })?;
    let marker = seal_marker_path(images_dir, &path);
    if marker.is_file() {
        return sealed_base(&marker, path);
    }
    let pulled = image::pulled_base_for_object(images_dir, &path)
        .map_err(|error| Failure::new(EXIT_IMAGE_STATE, error))?;
    match pulled {
        Some(upstream) if upstream.clone_safe => {
            image::make_object_read_only(&upstream.path)
                .map_err(|error| Failure::new(EXIT_IMAGE_STATE, error))?;
            Ok(BaseImage::Upstream(upstream))
        }
        Some(upstream) => Err(not_clone_safe(&upstream.alias)),
        None => Err(Failure::new(
            EXIT_IMAGE_STATE,
            format!(
                "sealed marker missing for {}; run `vzctl image seal` first",
                path.display()
            ),
        )),
    }
}

/// Error for pulled images that still need bake and seal (e.g. `arch-latest`).
pub(crate) fn not_clone_safe(alias: &str) -> Failure {
    Failure::new(
        EXIT_IMAGE_STATE,
        format!(
            "image {alias} is pulled but not clone-safe; run `vzctl image bake {alias} --tag v1` and `vzctl image seal {alias} --tag v1` first",
        ),
    )
}

fn sealed_base(marker: &Path, path: PathBuf) -> Result<BaseImage, Failure> {
    let name = path
        .file_stem()
        .and_then(|value| value.to_str())
        .unwrap_or("image")
        .to_string();
    let sealed = read_existing_seal(marker, &path, name)?;
    if sealed.image_format != "raw" {
        return Err(Failure::new(
            EXIT_INVALID_INPUT,
            format!(
                "vm create requires a sealed raw image; {} is {}",
                sealed.source_path.display(),
                sealed.image_format
            ),
        ));
    }
    Ok(BaseImage::Sealed(sealed))
}
