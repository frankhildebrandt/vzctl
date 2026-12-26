use crate::exit::{
    EXIT_IMAGE_ARCH, EXIT_IMAGE_CHECKSUM, EXIT_IMAGE_NETWORK, EXIT_IMAGE_STATE, EXIT_INVALID_INPUT,
    EXIT_UNAVAILABLE,
};
use crate::failure::Failure;
use serde_json::{json, Value};
use sha2::{Digest, Sha256, Sha512};
use std::fs::{self, File};
use std::io::{self, IsTerminal, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{SystemTime, UNIX_EPOCH};

mod catalog;
mod signature;
mod store;
mod upstream;

use catalog::{
    catalog_entry, CatalogEntry, Checksum, HashAlgorithm, Resolver, SourceFormat, CATALOG,
};

use signature::verify_checksum_signature;
pub(crate) use signature::{PullVerification, SignatureMode};
pub(crate) use store::{
    already_baked, existing_tag_sealed_digest, mark_aliases_baked, mark_aliases_sealed,
    prepare_alias_for_bake, prepare_alias_for_seal, resolve_alias_for_vm, resolve_alias_pulled,
    resolve_alias_tag, stack_base, tagged_seal_ready, valid_image_tag, BakeResult,
};
use store::{is_safe_alias, safe_object_path, safe_relative_image_path, state_error};
pub(crate) use upstream::{make_object_read_only, pulled_base_for_object, UpstreamBase};

#[derive(Debug, Clone, Eq, PartialEq)]
pub struct PullResult {
    pub requested_alias: String,
    pub canonical_alias: String,
    pub distribution: String,
    pub release: String,
    pub source_url: String,
    pub source_format: String,
    pub source_algorithm: String,
    pub source_digest: String,
    pub normalized_digest: String,
    pub image_path: PathBuf,
    pub manifest_path: PathBuf,
    pub unchanged: bool,
    pub sealed: bool,
    pub aliases: Vec<String>,
    /// F68: `verified: <fpr>`, `pinned`, `unverified: <reason>` or `off`.
    pub checksum_trust: String,
}

#[derive(Debug)]
struct ResolvedSource {
    url: String,
    filename: String,
    format: SourceFormat,
    algorithm: HashAlgorithm,
    digest: String,
    release: Option<String>,
}

trait Fetcher {
    fn text(&self, url: &str) -> Result<String, Failure>;
    fn download(&self, url: &str, destination: &Path) -> Result<(), Failure>;
}

struct CurlFetcher {
    progress: bool,
}

impl CurlFetcher {
    fn new() -> Self {
        Self {
            progress: io::stderr().is_terminal() || progress_env_enabled(),
        }
    }
}

impl Fetcher for CurlFetcher {
    fn text(&self, url: &str) -> Result<String, Failure> {
        let output = Command::new("curl")
            .args(["--fail", "--location", "--silent", "--show-error"])
            .args(CURL_LIMITS)
            .arg(url)
            .output()
            .map_err(|error| {
                Failure::new(
                    EXIT_IMAGE_NETWORK,
                    format!("cannot start curl for {url}: {error}"),
                )
            })?;
        if !output.status.success() {
            return Err(Failure::new(
                EXIT_IMAGE_NETWORK,
                format!(
                    "cannot fetch {url}: {}",
                    String::from_utf8_lossy(&output.stderr).trim()
                ),
            ));
        }
        String::from_utf8(output.stdout).map_err(|error| {
            Failure::new(
                EXIT_IMAGE_NETWORK,
                format!("non-UTF-8 metadata from {url}: {error}"),
            )
        })
    }

    fn download(&self, url: &str, destination: &Path) -> Result<(), Failure> {
        let mut command = Command::new("curl");
        command
            .args(["--fail", "--location", "--show-error"])
            .args(CURL_LIMITS);
        if self.progress {
            command.arg("--progress-bar");
        } else {
            command.arg("--silent");
        }
        command.arg("--output").arg(destination).arg(url);
        let filename = destination
            .file_name()
            .and_then(|value| value.to_str())
            .unwrap_or("image");
        let label = format!("Downloading {filename}…");
        if self.progress && !io::stderr().is_terminal() {
            run_with_progress_relay(
                &mut command,
                &label,
                EXIT_IMAGE_NETWORK,
                &format!("download of {url}"),
            )
        } else {
            let status = command.status().map_err(|error| {
                Failure::new(
                    EXIT_IMAGE_NETWORK,
                    format!("cannot start curl for {url}: {error}"),
                )
            })?;
            if status.success() {
                Ok(())
            } else {
                Err(Failure::new(
                    EXIT_IMAGE_NETWORK,
                    format!("download failed for {url}"),
                ))
            }
        }
    }
}

/// Bounds connection setup, and transfers that stall below 1 KiB/s for a minute.
const CURL_LIMITS: [&str; 6] = [
    "--connect-timeout",
    "20",
    "--speed-limit",
    "1024",
    "--speed-time",
    "60",
];

/// Truthy `VZCTL_PROGRESS` forces phase lines on stderr (supervisor jobs, non-TTY).
pub fn progress_env_enabled() -> bool {
    match std::env::var("VZCTL_PROGRESS") {
        Ok(value) => {
            let v = value.trim();
            !v.is_empty()
                && v != "0"
                && !v.eq_ignore_ascii_case("false")
                && !v.eq_ignore_ascii_case("no")
        }
        Err(_) => false,
    }
}

fn progress_enabled() -> bool {
    io::stderr().is_terminal() || progress_env_enabled()
}

fn progress_status(message: &str) {
    if progress_enabled() {
        eprintln!("{message}");
    }
}

pub fn pull(alias: &str, images_dir: &Path) -> Result<PullResult, Failure> {
    let verification = PullVerification {
        signature: SignatureMode::from_env()?,
        expect_digest: None,
    };
    pull_verified(alias, images_dir, &verification)
}

pub fn pull_verified(
    alias: &str,
    images_dir: &Path,
    verification: &PullVerification,
) -> Result<PullResult, Failure> {
    pull_with_verification(alias, images_dir, &CurlFetcher::new(), true, verification)
}

#[cfg(test)]
fn pull_with(
    alias: &str,
    images_dir: &Path,
    fetcher: &dyn Fetcher,
    enforce_host_arch: bool,
) -> Result<PullResult, Failure> {
    let verification = PullVerification {
        signature: SignatureMode::Off,
        expect_digest: None,
    };
    pull_with_verification(alias, images_dir, fetcher, enforce_host_arch, &verification)
}

fn pull_with_verification(
    alias: &str,
    images_dir: &Path,
    fetcher: &dyn Fetcher,
    enforce_host_arch: bool,
    verification: &PullVerification,
) -> Result<PullResult, Failure> {
    if enforce_host_arch && !matches!(std::env::consts::ARCH, "aarch64") {
        return Err(Failure::new(
            EXIT_IMAGE_ARCH,
            format!(
                "image pull supports ARM64 hosts only; detected {}",
                std::env::consts::ARCH
            ),
        ));
    }
    let entry = catalog_entry(alias).ok_or_else(|| {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!(
                "unknown image alias {alias}; supported aliases: {}",
                aliases().join(", ")
            ),
        )
    })?;
    progress_status(&format!("Resolving {alias}…"));
    let source = resolve_source(entry, fetcher)?;
    validate_digest_text(source.algorithm, &source.digest)?;

    fs::create_dir_all(images_dir.join("objects")).map_err(state_error)?;
    fs::create_dir_all(images_dir.join("aliases")).map_err(state_error)?;
    fs::create_dir_all(images_dir.join(".tmp")).map_err(state_error)?;

    // F68: pinned digest (fail before downloading when algorithms match).
    if let Some((algorithm, expected)) = verification.expected() {
        if algorithm == source.algorithm && expected != source.digest.to_ascii_lowercase() {
            return Err(Failure::new(
                EXIT_IMAGE_CHECKSUM,
                format!(
                    "upstream {} for {} is {}, but --expect-digest pins {expected}",
                    algorithm.name(),
                    source.filename,
                    source.digest
                ),
            ));
        }
    }
    // F68: OpenPGP signature of the upstream checksum file, where pinned.
    let signature_status = match entry.resolver {
        Resolver::Static {
            checksum: Checksum::Remote { url, algorithm },
            filename,
            ..
        } if verification.signature != SignatureMode::Off => {
            progress_status("Verifying checksum signature…");
            let text = fetcher.text(url)?;
            let status = verify_checksum_signature(
                fetcher,
                url,
                &text,
                &images_dir.join(".tmp"),
                verification.signature,
            )?;
            // The signed text must yield the digest we are about to trust.
            if digest_from_checksum(&text, filename, algorithm)? != source.digest {
                return Err(Failure::new(
                    EXIT_IMAGE_CHECKSUM,
                    "checksum file changed between fetches; refusing to continue",
                ));
            }
            status
        }
        Resolver::Static {
            checksum: Checksum::Inline { .. },
            ..
        } => "pinned".to_string(),
        Resolver::GithubTagged { .. } => "pinned".to_string(),
        _ if verification.signature == SignatureMode::Require => {
            return Err(Failure::new(
                EXIT_IMAGE_CHECKSUM,
                format!("signature required but {alias} has no signed checksum source"),
            ));
        }
        _ => "off".to_string(),
    };
    if signature_status != "off" {
        progress_status(&format!("Checksum trust: {signature_status}"));
    }

    if let Some(mut result) = unchanged_result(alias, entry, &source, images_dir)? {
        progress_status(&format!("Image {alias} is unchanged"));
        result.checksum_trust = signature_status;
        return Ok(result);
    }

    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let work_dir = images_dir
        .join(".tmp")
        .join(format!("pull-{}-{nonce}", std::process::id()));
    fs::create_dir(&work_dir).map_err(state_error)?;
    let downloaded = work_dir.join(&source.filename);
    let operation = (|| {
        progress_status(&format!("Downloading {}…", source.filename));
        fetcher.download(&source.url, &downloaded)?;
        progress_status("Verifying checksum…");
        if let Some((algorithm, expected)) = verification.expected() {
            if algorithm != source.algorithm {
                let actual = hash_file(&downloaded, algorithm)?;
                if actual != expected {
                    return Err(Failure::new(
                        EXIT_IMAGE_CHECKSUM,
                        format!(
                            "{} mismatch for {} against --expect-digest: expected {expected}, got {actual}",
                            algorithm.name(),
                            source.filename
                        ),
                    ));
                }
            }
        }
        let actual = hash_file(&downloaded, source.algorithm)?;
        if actual != source.digest.to_ascii_lowercase() {
            return Err(Failure::new(
                EXIT_IMAGE_CHECKSUM,
                format!(
                    "{} mismatch for {}: expected {}, got {}",
                    source.algorithm.name(),
                    source.filename,
                    source.digest,
                    actual
                ),
            ));
        }

        let normalized = work_dir.join("normalized.raw");
        progress_status("Normalizing image…");
        normalize(&downloaded, source.format, &normalized, &work_dir)?;
        let normalized_digest = hash_file(&normalized, HashAlgorithm::Sha256)?;
        let relative_object = format!("objects/{normalized_digest}.raw");
        let image_path = images_dir.join(&relative_object);
        if image_path.exists() {
            fs::remove_file(&normalized).map_err(state_error)?;
        } else {
            fs::rename(&normalized, &image_path).map_err(state_error)?;
        }
        // Pulled objects are shared read-only bases for linked clones.
        make_object_read_only(&image_path)
            .map_err(|error| Failure::new(EXIT_IMAGE_STATE, error))?;

        let release = source
            .release
            .as_deref()
            .unwrap_or(entry.release)
            .to_string();
        let previous = store::read_alias_manifest(images_dir, entry.canonical)
            .map_err(|error| Failure::new(EXIT_IMAGE_STATE, error))?;
        let manifest = keep_tagged_products(
            alias_manifest(
                entry,
                &source,
                &normalized_digest,
                &relative_object,
                &release,
            ),
            previous.as_ref(),
        );
        for registered_alias in entry.aliases {
            write_json_atomic(
                &images_dir
                    .join("aliases")
                    .join(format!("{registered_alias}.json")),
                &manifest,
            )?;
        }
        Ok(PullResult {
            checksum_trust: String::new(),
            requested_alias: alias.to_string(),
            canonical_alias: entry.canonical.to_string(),
            distribution: entry.distribution.to_string(),
            release,
            source_url: source.url.clone(),
            source_format: source.format.label().to_string(),
            source_algorithm: source.algorithm.name().to_string(),
            source_digest: source.digest.clone(),
            normalized_digest,
            image_path,
            manifest_path: images_dir.join("aliases").join(format!("{alias}.json")),
            unchanged: false,
            sealed: false,
            aliases: entry
                .aliases
                .iter()
                .map(|value| value.to_string())
                .collect(),
        })
    })();
    let _ = fs::remove_dir_all(&work_dir);
    operation.map(|mut result| {
        result.checksum_trust = signature_status;
        result
    })
}

/// True when the catalog marks `alias` as bootable without `image seal`.
/// Unknown aliases are never clone-safe.
pub fn is_clone_safe(alias: &str) -> bool {
    catalog_entry(alias).is_some_and(|entry| entry.clone_safe)
}

pub fn aliases() -> Vec<&'static str> {
    CATALOG
        .iter()
        .flat_map(|entry| entry.aliases.iter().copied())
        .collect()
}

#[derive(Debug, Clone, Eq, PartialEq)]
pub struct ListImageTag {
    pub tag: String,
    pub path: PathBuf,
    pub sha256: String,
    pub format: String,
    pub baked: bool,
    pub sealed: bool,
    pub agent_version: Option<String>,
}

#[derive(Debug, Clone, Eq, PartialEq)]
pub struct ListImage {
    pub alias: String,
    pub canonical_alias: String,
    pub aliases: Vec<String>,
    pub distribution: String,
    pub release: String,
    pub architecture: String,
    pub path: PathBuf,
    pub sha256: String,
    pub format: String,
    pub baked: bool,
    pub sealed: bool,
    pub agent_version: Option<String>,
    pub clone_safe: bool,
    pub tags: Vec<ListImageTag>,
}

#[derive(Debug, Clone, Eq, PartialEq)]
pub struct CatalogAlias {
    pub alias: String,
    pub aliases: Vec<String>,
    pub distribution: String,
    pub release: String,
    pub clone_safe: bool,
}

#[derive(Debug, Clone, Eq, PartialEq)]
pub struct ListResult {
    pub images_dir: PathBuf,
    pub images: Vec<ListImage>,
    pub catalog: Vec<CatalogAlias>,
}

pub fn catalog() -> Vec<CatalogAlias> {
    CATALOG
        .iter()
        .map(|entry| CatalogAlias {
            alias: entry.canonical.to_string(),
            aliases: entry
                .aliases
                .iter()
                .map(|value| (*value).to_string())
                .collect(),
            distribution: entry.distribution.to_string(),
            release: entry.release.to_string(),
            clone_safe: entry.clone_safe,
        })
        .collect()
}

pub fn list(images_dir: &Path) -> Result<ListResult, Failure> {
    let mut images = Vec::new();
    let aliases_directory = images_dir.join("aliases");
    if aliases_directory.is_dir() {
        let mut entries: Vec<_> = fs::read_dir(&aliases_directory)
            .map_err(state_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(state_error)?;
        entries.sort_by_key(|entry| entry.file_name());
        for entry in entries {
            let path = entry.path();
            if path.extension().and_then(|value| value.to_str()) != Some("json") {
                continue;
            }
            let alias = path
                .file_stem()
                .and_then(|value| value.to_str())
                .filter(|value| is_safe_alias(value))
                .ok_or_else(|| {
                    Failure::new(
                        EXIT_IMAGE_STATE,
                        format!("invalid alias manifest name {}", path.display()),
                    )
                })?
                .to_string();
            images.push(list_image_from_manifest(images_dir, &alias, &path)?);
        }
    }
    Ok(ListResult {
        images_dir: images_dir.to_path_buf(),
        images,
        catalog: catalog(),
    })
}

fn list_image_from_manifest(
    images_dir: &Path,
    alias: &str,
    manifest_path: &Path,
) -> Result<ListImage, Failure> {
    let bytes = fs::read(manifest_path).map_err(state_error)?;
    let manifest: Value = serde_json::from_slice(&bytes).map_err(|error| {
        Failure::new(
            EXIT_IMAGE_STATE,
            format!(
                "invalid alias manifest {}: {error}",
                manifest_path.display()
            ),
        )
    })?;
    if manifest["apiVersion"] != "vzctl.dev/image-alias/v1" {
        return Err(Failure::new(
            EXIT_IMAGE_STATE,
            format!("unsupported alias manifest {}", manifest_path.display()),
        ));
    }
    let tags = list_tags_from_manifest(images_dir, &manifest)?;
    let object_relative = safe_object_path(&manifest)?;
    let object_sha = manifest["image"]["sha256"]
        .as_str()
        .ok_or_else(|| Failure::new(EXIT_IMAGE_STATE, "alias manifest lacks image.sha256"))?
        .to_string();
    let object_format = manifest["image"]["format"]
        .as_str()
        .unwrap_or("raw")
        .to_string();
    let (path, sha256, format, baked, sealed, agent_version) = if let Some(tag) = tags
        .iter()
        .find(|tag| tag.sealed)
        .or_else(|| tags.iter().find(|tag| tag.baked))
    {
        (
            tag.path.clone(),
            tag.sha256.clone(),
            tag.format.clone(),
            tag.baked,
            tag.sealed,
            tag.agent_version.clone(),
        )
    } else {
        (
            images_dir.join(&object_relative),
            object_sha,
            object_format,
            false,
            false,
            None,
        )
    };
    let aliases = manifest["aliases"]
        .as_array()
        .map(|values| {
            values
                .iter()
                .filter_map(|value| value.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();
    let canonical_alias = manifest["canonical_alias"]
        .as_str()
        .unwrap_or(alias)
        .to_string();
    Ok(ListImage {
        alias: alias.to_string(),
        clone_safe: is_clone_safe(&canonical_alias),
        canonical_alias,
        aliases,
        distribution: manifest["distribution"].as_str().unwrap_or("").to_string(),
        release: manifest["release"].as_str().unwrap_or("").to_string(),
        architecture: manifest["architecture"]
            .as_str()
            .unwrap_or("arm64")
            .to_string(),
        path,
        sha256,
        format,
        baked,
        sealed,
        agent_version,
        tags,
    })
}

fn list_tags_from_manifest(
    images_dir: &Path,
    manifest: &Value,
) -> Result<Vec<ListImageTag>, Failure> {
    let Some(tags_object) = manifest.get("tags").and_then(Value::as_object) else {
        return Ok(Vec::new());
    };
    let mut tags = Vec::new();
    for (tag, entry) in tags_object {
        if !valid_image_tag(tag) {
            continue;
        }
        let sealed = entry.get("sealed") == Some(&Value::Bool(true));
        let baked = entry.get("baked") == Some(&Value::Bool(true));
        let (relative, sha256, format, agent_version) = if sealed {
            (
                safe_relative_image_path(entry, &["sealed_image", "path"], "sealed")?,
                entry["sealed_image"]["sha256"]
                    .as_str()
                    .ok_or_else(|| {
                        Failure::new(
                            EXIT_IMAGE_STATE,
                            "alias manifest tag lacks sealed_image.sha256",
                        )
                    })?
                    .to_string(),
                entry["sealed_image"]["format"]
                    .as_str()
                    .unwrap_or("raw")
                    .to_string(),
                entry
                    .pointer("/baked_image/agent_version")
                    .and_then(Value::as_str)
                    .or_else(|| entry["sealed_image"]["agent_version"].as_str())
                    .map(str::to_string),
            )
        } else if baked {
            (
                safe_relative_image_path(entry, &["baked_image", "path"], "baked")?,
                entry["baked_image"]["sha256"]
                    .as_str()
                    .ok_or_else(|| {
                        Failure::new(
                            EXIT_IMAGE_STATE,
                            "alias manifest tag lacks baked_image.sha256",
                        )
                    })?
                    .to_string(),
                entry["baked_image"]["format"]
                    .as_str()
                    .unwrap_or("raw")
                    .to_string(),
                entry["baked_image"]["agent_version"]
                    .as_str()
                    .map(str::to_string),
            )
        } else {
            continue;
        };
        tags.push(ListImageTag {
            tag: tag.clone(),
            path: images_dir.join(relative),
            sha256,
            format,
            baked: baked || sealed,
            sealed,
            agent_version,
        });
    }
    tags.sort_by(|left, right| left.tag.cmp(&right.tag));
    Ok(tags)
}

fn resolve_source(entry: &CatalogEntry, fetcher: &dyn Fetcher) -> Result<ResolvedSource, Failure> {
    match entry.resolver {
        Resolver::Static {
            url,
            filename,
            checksum,
            format,
        } => {
            let (algorithm, digest) = match checksum {
                Checksum::Inline { algorithm, digest } => (algorithm, digest.to_string()),
                Checksum::Remote { url, algorithm } => {
                    let text = fetcher.text(url)?;
                    (algorithm, digest_from_checksum(&text, filename, algorithm)?)
                }
            };
            Ok(ResolvedSource {
                url: url.to_string(),
                filename: filename.to_string(),
                format,
                algorithm,
                digest,
                release: None,
            })
        }
        Resolver::FedoraCoreOs => {
            let metadata_url = "https://builds.coreos.fedoraproject.org/streams/stable.json";
            let metadata: Value =
                serde_json::from_str(&fetcher.text(metadata_url)?).map_err(|error| {
                    Failure::new(
                        EXIT_IMAGE_NETWORK,
                        format!("invalid Fedora CoreOS stream metadata: {error}"),
                    )
                })?;
            let disk = &metadata["architectures"]["aarch64"]["artifacts"]["qemu"]["formats"]
                ["qcow2.xz"]["disk"];
            let url = required_json_string(disk, "location", "Fedora CoreOS location")?;
            let digest = required_json_string(disk, "sha256", "Fedora CoreOS sha256")?;
            let release = metadata["architectures"]["aarch64"]["artifacts"]["qemu"]["release"]
                .as_str()
                .map(str::to_string);
            Ok(ResolvedSource {
                filename: url
                    .rsplit('/')
                    .next()
                    .unwrap_or("fedora-coreos.qcow2.xz")
                    .to_string(),
                url,
                format: SourceFormat::Qcow2Xz,
                algorithm: HashAlgorithm::Sha256,
                digest,
                release,
            })
        }
        Resolver::Flatcar => {
            let version_url =
                "https://stable.release.flatcar-linux.net/arm64-usr/current/version.txt";
            let version_text = fetcher.text(version_url)?;
            let version = version_text
                .lines()
                .find_map(|line| line.strip_prefix("FLATCAR_VERSION="))
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .ok_or_else(|| {
                    Failure::new(
                        EXIT_IMAGE_NETWORK,
                        "Flatcar version metadata lacks FLATCAR_VERSION",
                    )
                })?;
            let base = format!("https://stable.release.flatcar-linux.net/arm64-usr/{version}");
            let filename = "flatcar_production_qemu_uefi_image.img.bz2";
            let checksum_url = format!("{base}/{filename}.DIGESTS");
            let checksum = fetcher.text(&checksum_url)?;
            Ok(ResolvedSource {
                url: format!("{base}/{filename}"),
                filename: filename.to_string(),
                format: SourceFormat::RawBz2,
                algorithm: HashAlgorithm::Sha512,
                digest: digest_from_checksum(&checksum, filename, HashAlgorithm::Sha512)?,
                release: Some(version.to_string()),
            })
        }
        Resolver::GithubLatest {
            repository,
            asset,
            format,
        } => resolve_github_asset(fetcher, repository, "latest", asset, None, format),
        Resolver::GithubTagged {
            repository,
            tag,
            asset,
            sha256,
            format,
        } => {
            let selector = format!("tags/{tag}");
            resolve_github_asset(fetcher, repository, &selector, asset, Some(sha256), format)
        }
    }
}

/// Resolves a GitHub release asset; `pinned_sha256` replaces the published digest.
fn resolve_github_asset(
    fetcher: &dyn Fetcher,
    repository: &str,
    selector: &str,
    asset_name: &str,
    pinned_sha256: Option<&str>,
    format: SourceFormat,
) -> Result<ResolvedSource, Failure> {
    let api_url = format!("https://api.github.com/repos/{repository}/releases/{selector}");
    let release: Value = serde_json::from_str(&fetcher.text(&api_url)?).map_err(|error| {
        Failure::new(
            EXIT_IMAGE_NETWORK,
            format!("invalid GitHub release metadata for {repository}: {error}"),
        )
    })?;
    let asset = release["assets"]
        .as_array()
        .and_then(|assets| assets.iter().find(|asset| asset["name"] == asset_name))
        .ok_or_else(|| {
            Failure::new(
                EXIT_IMAGE_NETWORK,
                format!("GitHub release for {repository} has no asset {asset_name}"),
            )
        })?;
    let digest = match pinned_sha256 {
        Some(digest) => digest.to_string(),
        None => required_json_string(asset, "digest", "GitHub asset digest")?
            .strip_prefix("sha256:")
            .ok_or_else(|| {
                Failure::new(
                    EXIT_IMAGE_CHECKSUM,
                    format!("GitHub asset {asset_name} has no SHA256 digest"),
                )
            })?
            .to_string(),
    };
    Ok(ResolvedSource {
        url: required_json_string(asset, "browser_download_url", "GitHub asset URL")?,
        filename: asset_name.to_string(),
        format,
        algorithm: HashAlgorithm::Sha256,
        digest,
        release: release["tag_name"].as_str().map(str::to_string),
    })
}

fn required_json_string(value: &Value, key: &str, label: &str) -> Result<String, Failure> {
    value[key]
        .as_str()
        .filter(|value| !value.is_empty())
        .map(str::to_string)
        .ok_or_else(|| {
            Failure::new(
                EXIT_IMAGE_NETWORK,
                format!("upstream metadata lacks {label}"),
            )
        })
}

fn digest_from_checksum(
    text: &str,
    filename: &str,
    algorithm: HashAlgorithm,
) -> Result<String, Failure> {
    let candidates = text
        .split(|character: char| character.is_whitespace() || matches!(character, '=' | '(' | ')'))
        .filter(|token| token.len() == algorithm.hex_len())
        .filter(|token| token.chars().all(|character| character.is_ascii_hexdigit()))
        .map(str::to_ascii_lowercase)
        .collect::<Vec<_>>();
    let digest = text
        .lines()
        .filter(|line| line.contains(filename))
        .find_map(|line| {
            line.split(|character: char| {
                character.is_whitespace() || matches!(character, '=' | '(' | ')')
            })
            .find(|token| {
                token.len() == algorithm.hex_len()
                    && token.chars().all(|character| character.is_ascii_hexdigit())
            })
        })
        .map(str::to_ascii_lowercase)
        .or_else(|| (candidates.len() == 1).then(|| candidates[0].clone()))
        .ok_or_else(|| {
            Failure::new(
                EXIT_IMAGE_CHECKSUM,
                format!(
                    "cannot find {} checksum for {filename} in upstream metadata",
                    algorithm.name()
                ),
            )
        })?;
    validate_digest_text(algorithm, &digest)?;
    Ok(digest)
}

fn validate_digest_text(algorithm: HashAlgorithm, digest: &str) -> Result<(), Failure> {
    if digest.len() == algorithm.hex_len()
        && digest
            .chars()
            .all(|character| character.is_ascii_hexdigit())
    {
        Ok(())
    } else {
        Err(Failure::new(
            EXIT_IMAGE_CHECKSUM,
            format!("invalid {} digest from upstream", algorithm.name()),
        ))
    }
}

pub(crate) fn sha256_file(path: &Path) -> Result<String, Failure> {
    hash_file(path, HashAlgorithm::Sha256)
}

fn hash_file(path: &Path, algorithm: HashAlgorithm) -> Result<String, Failure> {
    match algorithm {
        HashAlgorithm::Sha256 => hash_with(Sha256::new(), path),
        HashAlgorithm::Sha512 => hash_with(Sha512::new(), path),
    }
}

fn hash_with(mut hasher: impl Digest, path: &Path) -> Result<String, Failure> {
    let mut file = File::open(path).map_err(state_error)?;
    let mut buffer = vec![0_u8; 1024 * 1024];
    loop {
        let read = file.read(&mut buffer).map_err(state_error)?;
        if read == 0 {
            return Ok(hex::encode(hasher.finalize()));
        }
        hasher.update(&buffer[..read]);
    }
}

fn normalize(
    source: &Path,
    format: SourceFormat,
    destination: &Path,
    work_dir: &Path,
) -> Result<(), Failure> {
    match format {
        SourceFormat::Raw => fs::copy(source, destination)
            .map(|_| ())
            .map_err(state_error),
        SourceFormat::RawTarXz => {
            let disk = File::create(destination).map_err(state_error)?;
            run_checked(
                Command::new("/usr/bin/tar")
                    .arg("-xOf")
                    .arg(source)
                    .arg("disk.raw")
                    .stdout(disk),
                "tar",
            )
        }
        SourceFormat::Qcow2 => qemu_convert(source, destination),
        SourceFormat::RawZst => decode("zstd", source, destination),
        SourceFormat::RawBz2 => decode("bzip2", source, destination),
        SourceFormat::Qcow2Xz => {
            let unpacked = work_dir.join("source.qcow2");
            decode("xz", source, &unpacked)?;
            qemu_convert(&unpacked, destination)
        }
        SourceFormat::Ova => {
            let extracted = work_dir.join("ova");
            fs::create_dir(&extracted).map_err(state_error)?;
            run_checked(
                Command::new("tar")
                    .arg("-xf")
                    .arg(source)
                    .arg("-C")
                    .arg(&extracted),
                "tar",
            )?;
            let disk = find_file_with_extension(&extracted, "vmdk")?.ok_or_else(|| {
                Failure::new(EXIT_IMAGE_STATE, "Photon OVA contains no VMDK disk")
            })?;
            qemu_convert(&disk, destination)
        }
        SourceFormat::ZipQcow2 => {
            let extracted = work_dir.join("zip");
            fs::create_dir(&extracted).map_err(state_error)?;
            run_checked(
                Command::new("unzip")
                    .arg("-q")
                    .arg(source)
                    .arg("-d")
                    .arg(&extracted),
                "unzip",
            )?;
            let disk = find_file_with_extension(&extracted, "qcow2")?.ok_or_else(|| {
                Failure::new(EXIT_IMAGE_STATE, "Arch VM archive contains no qcow2 disk")
            })?;
            qemu_convert(&disk, destination)
        }
    }
}

fn decode(program: &str, source: &Path, destination: &Path) -> Result<(), Failure> {
    let output = File::create(destination).map_err(state_error)?;
    let mut command = Command::new(program);
    command.arg("-dc").arg(source).stdout(Stdio::from(output));
    run_checked(&mut command, program)
}

fn qemu_convert(source: &Path, destination: &Path) -> Result<(), Failure> {
    let qemu = crate::hostbin::resolve("qemu-img")
        .map_err(|error| Failure::new(EXIT_UNAVAILABLE, error))?;
    let mut command = Command::new(qemu);
    command.arg("convert");
    if progress_enabled() {
        command.arg("-p");
    }
    command.arg("-O").arg("raw").arg(source).arg(destination);
    if progress_enabled() && !io::stderr().is_terminal() {
        run_with_progress_relay(
            &mut command,
            "Normalizing image…",
            EXIT_IMAGE_STATE,
            "qemu-img convert",
        )
    } else {
        run_checked(&mut command, "qemu-img")
    }
}

fn run_checked(command: &mut Command, program: &str) -> Result<(), Failure> {
    let status = command.status().map_err(|error| {
        Failure::new(
            EXIT_UNAVAILABLE,
            format!("{program} is required for image normalization: {error}"),
        )
    })?;
    if status.success() {
        Ok(())
    } else {
        Err(Failure::new(
            EXIT_IMAGE_STATE,
            format!("{program} failed while normalizing the image"),
        ))
    }
}

/// Run a child with piped stderr and emit newline percent lines for job logs.
///
/// curl `--progress-bar` and `qemu-img -p` update a single TTY line with CR;
/// supervisor job logs only see LF-delimited lines.
fn run_with_progress_relay(
    command: &mut Command,
    label: &str,
    fail_code: u8,
    context: &str,
) -> Result<(), Failure> {
    command.stderr(Stdio::piped());
    let mut child = command.spawn().map_err(|error| {
        Failure::new(
            EXIT_UNAVAILABLE,
            format!("{context} failed to start: {error}"),
        )
    })?;
    let mut stderr = child
        .stderr
        .take()
        .ok_or_else(|| Failure::new(EXIT_IMAGE_STATE, format!("{context} missing stderr pipe")))?;
    let relay_label = label.to_string();
    let relay = thread::spawn(move || relay_cr_progress(&mut stderr, &relay_label));
    let status = child
        .wait()
        .map_err(|error| Failure::new(EXIT_IMAGE_STATE, format!("{context} failed: {error}")))?;
    let relayed = relay.join().unwrap_or_default();
    if status.success() {
        if relayed.percent.is_some_and(|percent| percent < 100) {
            eprintln!("{label} 100%");
        }
        return Ok(());
    }
    let reason = relayed.message.map(|line| format!(": {line}"));
    Err(Failure::new(
        fail_code,
        format!("{context} failed{}", reason.unwrap_or_default()),
    ))
}

/// Last meter value and last diagnostic line seen on a relayed stderr.
#[derive(Default)]
struct RelayedOutput {
    percent: Option<u8>,
    message: Option<String>,
}

fn relay_cr_progress(reader: &mut impl Read, label: &str) -> RelayedOutput {
    let mut buf = [0_u8; 512];
    let mut current = Vec::new();
    let mut output = RelayedOutput::default();
    loop {
        let n = match reader.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(_) => break,
        };
        for &byte in &buf[..n] {
            if byte == b'\r' || byte == b'\n' {
                emit_progress_line(label, &current, &mut output);
                current.clear();
            } else {
                current.push(byte);
            }
        }
    }
    emit_progress_line(label, &current, &mut output);
    output
}

fn emit_progress_line(label: &str, raw: &[u8], output: &mut RelayedOutput) {
    let line = String::from_utf8_lossy(raw);
    let Some(percent) = parse_progress_percent(&line) else {
        if line.chars().any(char::is_alphanumeric) {
            output.message = Some(line.trim().to_string());
        }
        return;
    };
    if output.percent != Some(percent) {
        output.percent = Some(percent);
        eprintln!("{label} {percent}%");
    }
}

/// Parse curl `--progress-bar` (`12.4%`) and qemu-img `-p` (`(30.00/100%)`) meters.
fn parse_progress_percent(line: &str) -> Option<u8> {
    let trimmed = line.trim();
    let percent_at = trimmed.rfind('%')?;
    let before = trimmed[..percent_at].trim_end();
    let number = if let Some((left, right)) = before.rsplit_once('/') {
        if right.trim() == "100" {
            numeric_token(left.trim())?
        } else {
            numeric_token(before)?
        }
    } else {
        numeric_token(before)?
    };
    let value: f32 = number.parse().ok()?;
    Some(value.clamp(0.0, 100.0) as u8)
}

fn numeric_token(before: &str) -> Option<&str> {
    before
        .rsplit(|character: char| !character.is_ascii_digit() && character != '.')
        .find(|part| !part.is_empty())
}

fn find_file_with_extension(directory: &Path, extension: &str) -> Result<Option<PathBuf>, Failure> {
    let mut directories = vec![directory.to_path_buf()];
    while let Some(current) = directories.pop() {
        for entry in fs::read_dir(&current).map_err(state_error)? {
            let path = entry.map_err(state_error)?.path();
            if path.is_dir() {
                directories.push(path);
            } else if path
                .extension()
                .and_then(|value| value.to_str())
                .is_some_and(|value| value.eq_ignore_ascii_case(extension))
            {
                return Ok(Some(path));
            }
        }
    }
    Ok(None)
}

fn unchanged_result(
    alias: &str,
    entry: &CatalogEntry,
    source: &ResolvedSource,
    images_dir: &Path,
) -> Result<Option<PullResult>, Failure> {
    let manifest_path = images_dir.join("aliases").join(format!("{alias}.json"));
    if !manifest_path.is_file() {
        return Ok(None);
    }
    let manifest: Value = serde_json::from_slice(&fs::read(&manifest_path).map_err(state_error)?)
        .map_err(|error| {
        Failure::new(
            EXIT_IMAGE_STATE,
            format!(
                "invalid alias manifest {}: {error}",
                manifest_path.display()
            ),
        )
    })?;
    if manifest["apiVersion"] != "vzctl.dev/image-alias/v1"
        || manifest["source"]["digest"] != source.digest
        || manifest["source"]["algorithm"] != source.algorithm.name()
    {
        return Ok(None);
    }
    let relative = safe_object_path(&manifest)?;
    let object_path = images_dir.join(&relative);
    if !object_path.is_file() {
        return Ok(None);
    }
    let object_digest = manifest["image"]["sha256"]
        .as_str()
        .ok_or_else(|| Failure::new(EXIT_IMAGE_STATE, "alias manifest lacks image.sha256"))?;
    if hash_file(&object_path, HashAlgorithm::Sha256)? != object_digest {
        return Err(Failure::new(
            EXIT_IMAGE_CHECKSUM,
            format!("local image checksum mismatch: {}", object_path.display()),
        ));
    }
    let sealed = store::any_tag_sealed(&manifest) || manifest["sealed"] == true;
    // Pull idempotency only needs the content-addressed object. Tagged sealed
    // products are independent artifacts and are not re-hashed here.
    Ok(Some(PullResult {
        checksum_trust: String::new(),
        requested_alias: alias.to_string(),
        canonical_alias: entry.canonical.to_string(),
        distribution: entry.distribution.to_string(),
        release: manifest["release"]
            .as_str()
            .unwrap_or(entry.release)
            .to_string(),
        source_url: source.url.clone(),
        source_format: source.format.label().to_string(),
        source_algorithm: source.algorithm.name().to_string(),
        source_digest: source.digest.clone(),
        normalized_digest: object_digest.to_string(),
        image_path: object_path,
        manifest_path,
        unchanged: true,
        sealed,
        aliases: entry
            .aliases
            .iter()
            .map(|value| value.to_string())
            .collect(),
    }))
}

/// Tagged bakes and seals are artifacts of their own (configs pin them by
/// tag). A new upstream object must not drop them, or their seal markers
/// are orphaned and the next seal of the tag overwrites the sealed image.
fn keep_tagged_products(mut manifest: Value, previous: Option<&Value>) -> Value {
    let Some(previous) = previous else {
        return manifest;
    };
    for key in ["tags", "baked", "baked_image", "sealed", "sealed_image"] {
        if let Some(value) = previous.get(key) {
            manifest[key] = value.clone();
        }
    }
    manifest
}

fn alias_manifest(
    entry: &CatalogEntry,
    source: &ResolvedSource,
    normalized_digest: &str,
    relative_object: &str,
    release: &str,
) -> Value {
    json!({
        "apiVersion": "vzctl.dev/image-alias/v1",
        "canonical_alias": entry.canonical,
        "aliases": entry.aliases,
        "distribution": entry.distribution,
        "release": release,
        "architecture": "arm64",
        "sealed": false,
        "tags": {},
        "source": {
            "url": source.url,
            "filename": source.filename,
            "format": source.format.label(),
            "algorithm": source.algorithm.name(),
            "digest": source.digest,
        },
        "image": {
            "path": relative_object,
            "format": "raw",
            "sha256": normalized_digest,
        },
    })
}

fn write_json_atomic(path: &Path, value: &Value) -> Result<(), Failure> {
    let temporary = path.with_extension(format!("json.tmp-{}", std::process::id()));
    let bytes = serde_json::to_vec_pretty(value).map_err(|error| {
        Failure::new(
            EXIT_IMAGE_STATE,
            format!("cannot serialize image alias: {error}"),
        )
    })?;
    {
        let mut file = File::create(&temporary).map_err(state_error)?;
        file.write_all(&bytes).map_err(state_error)?;
        file.write_all(b"\n").map_err(state_error)?;
        file.sync_all().map_err(state_error)?;
    }
    fs::rename(&temporary, path).map_err(state_error)
}

#[cfg(test)]
mod tests {
    use super::signature::{evaluate_gpg_status, signature_spec, UBUNTU_CLOUD_IMAGE_KEY};
    use super::*;
    use std::cell::RefCell;
    use std::collections::HashMap;

    struct FakeFetcher {
        texts: HashMap<String, String>,
        downloads: HashMap<String, Vec<u8>>,
        download_count: RefCell<usize>,
    }

    impl Fetcher for FakeFetcher {
        fn text(&self, url: &str) -> Result<String, Failure> {
            self.texts
                .get(url)
                .cloned()
                .ok_or_else(|| Failure::new(EXIT_IMAGE_NETWORK, format!("missing {url}")))
        }

        fn download(&self, url: &str, destination: &Path) -> Result<(), Failure> {
            *self.download_count.borrow_mut() += 1;
            fs::write(
                destination,
                self.downloads
                    .get(url)
                    .ok_or_else(|| Failure::new(EXIT_IMAGE_NETWORK, format!("missing {url}")))?,
            )
            .map_err(state_error)
        }
    }

    fn temporary_directory(name: &str) -> PathBuf {
        static NEXT_FIXTURE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let fixture = NEXT_FIXTURE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "vzctl-image-{name}-{fixture}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&path).unwrap();
        path
    }

    #[test]
    fn catalog_contains_every_documented_alias_and_coreos_is_shared() {
        assert_eq!(
            aliases(),
            vec![
                "ubuntu-latest",
                "ubuntu-26.04",
                "ubuntu-24.04",
                "ubuntu-22.04",
                "ubuntu-20.04",
                "debian-latest",
                "debian-13",
                "debian-13-raw",
                "debian-12",
                "debian-11",
                "alpine-latest",
                "arch-latest",
                "fedora-latest",
                "rocky-latest",
                "alma-latest",
                "opensuse-latest",
                "fedora-coreos-latest",
                "coreos-latest",
                "flatcar-latest",
                "photon-latest",
                "opensuse-microos-latest",
                "talos-latest",
            ]
        );
        assert_eq!(
            catalog_entry("coreos-latest").unwrap().canonical,
            "fedora-coreos-latest"
        );
        assert!(std::ptr::eq(
            catalog_entry("coreos-latest").unwrap(),
            catalog_entry("fedora-coreos-latest").unwrap()
        ));
    }

    #[test]
    fn versioned_ubuntu_and_debian_aliases_resolve_static_urls() {
        assert!(is_safe_alias("ubuntu-24.04"));
        assert!(is_safe_alias("debian-12"));
        assert!(!is_safe_alias("../escape"));
        assert!(!is_safe_alias(""));

        let ubuntu = catalog_entry("ubuntu-24.04").unwrap();
        assert_eq!(ubuntu.distribution, "Ubuntu");
        assert_eq!(ubuntu.release, "24.04 LTS");
        let Resolver::Static { url, filename, .. } = ubuntu.resolver else {
            panic!("expected static resolver")
        };
        assert!(url.contains("/24.04/"));
        assert!(filename.contains("24.04"));

        let debian = catalog_entry("debian-12").unwrap();
        assert_eq!(debian.distribution, "Debian");
        assert_eq!(debian.release, "12 (Bookworm)");
        let Resolver::Static { url, filename, .. } = debian.resolver else {
            panic!("expected static resolver")
        };
        assert!(url.contains("/bookworm/"));
        assert!(filename.contains("debian-12"));
    }

    #[test]
    fn debian_raw_uses_only_the_disk_member_of_the_verified_archive() {
        let entry = catalog_entry("debian-13-raw").unwrap();
        assert!(entry.clone_safe);
        let Resolver::Static {
            format, filename, ..
        } = entry.resolver
        else {
            panic!("expected static resolver")
        };
        assert_eq!(filename, "debian-13-generic-arm64.tar.xz");
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join(filename);
        let destination = dir.path().join("normalized.raw");
        fs::write(dir.path().join("disk.raw"), b"guest disk").unwrap();
        fs::write(dir.path().join("metadata"), b"other content").unwrap();
        let archive = |members: &[&str]| {
            assert!(Command::new("tar")
                .current_dir(dir.path())
                .arg("-cJf")
                .arg(&source)
                .args(members)
                .status()
                .unwrap()
                .success());
        };
        archive(&["metadata", "disk.raw"]);
        normalize(&source, format, &destination, dir.path()).unwrap();
        assert_eq!(fs::read(&destination).unwrap(), b"guest disk");
        archive(&["metadata"]);
        assert!(normalize(&source, format, &destination, dir.path()).is_err());
    }

    #[test]
    fn resolve_alias_for_vm_prefers_sealed_tag_over_pulled_object() {
        let directory = temporary_directory("vm-alias-resolve");
        fs::create_dir_all(directory.join("objects")).unwrap();
        fs::create_dir_all(directory.join("aliases")).unwrap();
        fs::create_dir_all(directory.join("sealed")).unwrap();
        let object_digest = hash_file_from_bytes(b"pulled");
        let relative_object = format!("objects/{object_digest}.raw");
        fs::write(directory.join(&relative_object), b"pulled").unwrap();
        let sealed = directory.join("sealed/ubuntu-24.04@v1.raw");
        fs::write(&sealed, b"sealed").unwrap();
        let marker = directory.join("ubuntu-24.04-v1.sealed.json");
        fs::write(&marker, b"{}").unwrap();
        write_json_atomic(
            &directory.join("aliases/ubuntu-24.04.json"),
            &json!({
                "apiVersion": "vzctl.dev/image-alias/v1",
                "canonical_alias": "ubuntu-24.04",
                "aliases": ["ubuntu-24.04"],
                "distribution": "Ubuntu",
                "release": "24.04 LTS",
                "architecture": "arm64",
                "sealed": true,
                "source": {
                    "url": "https://example.test/ubuntu.img",
                    "filename": "ubuntu.img",
                    "format": "qcow2",
                    "algorithm": "sha256",
                    "digest": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                },
                "image": {
                    "path": relative_object,
                    "format": "raw",
                    "sha256": object_digest,
                },
                "tags": {
                    "v1": {
                        "baked": true,
                        "sealed": true,
                        "sealed_image": {
                            "path": "sealed/ubuntu-24.04@v1.raw",
                            "format": "raw",
                            "sha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
                            "marker": marker,
                        }
                    }
                },
            }),
        )
        .unwrap();

        let resolved = resolve_alias_for_vm(&directory, "ubuntu-24.04")
            .unwrap()
            .unwrap();
        assert_eq!(resolved, sealed);
        assert_ne!(resolved, directory.join(relative_object));
        fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn checksum_parser_handles_gnu_bsd_and_signed_fedora_lines() {
        let digest = "a".repeat(64);
        assert_eq!(
            digest_from_checksum(
                &format!("{digest}  image.qcow2"),
                "image.qcow2",
                HashAlgorithm::Sha256
            )
            .unwrap(),
            digest
        );
        assert_eq!(
            digest_from_checksum(
                &format!("SHA256 (image.qcow2) = {digest}"),
                "image.qcow2",
                HashAlgorithm::Sha256
            )
            .unwrap(),
            digest
        );
    }

    #[test]
    fn checksum_mismatch_fails_without_publishing_alias() {
        let entry = catalog_entry("ubuntu-latest").unwrap();
        let Resolver::Static {
            url,
            filename,
            checksum: Checksum::Remote {
                url: checksum_url, ..
            },
            ..
        } = entry.resolver
        else {
            panic!("unexpected resolver")
        };
        let fetcher = FakeFetcher {
            texts: HashMap::from([(
                checksum_url.to_string(),
                format!("{}  {filename}", "0".repeat(64)),
            )]),
            downloads: HashMap::from([(url.to_string(), b"not the expected image".to_vec())]),
            download_count: RefCell::new(0),
        };
        let directory = temporary_directory("mismatch");
        let failure = pull_with("ubuntu-latest", &directory, &fetcher, false).unwrap_err();
        assert_eq!(failure.code, EXIT_IMAGE_CHECKSUM);
        assert!(!directory.join("aliases/ubuntu-latest.json").exists());
        fs::remove_dir_all(directory).unwrap();
    }

    fn ubuntu_fixture(digest: &str) -> (FakeFetcher, &'static str) {
        let entry = catalog_entry("ubuntu-latest").unwrap();
        let Resolver::Static {
            url,
            filename,
            checksum: Checksum::Remote {
                url: checksum_url, ..
            },
            ..
        } = entry.resolver
        else {
            panic!("unexpected resolver")
        };
        (
            FakeFetcher {
                texts: HashMap::from([(checksum_url.to_string(), format!("{digest}  {filename}"))]),
                downloads: HashMap::from([(url.to_string(), b"image".to_vec())]),
                download_count: RefCell::new(0),
            },
            checksum_url,
        )
    }

    #[test]
    fn expect_digest_mismatch_fails_before_download() {
        let (fetcher, _) = ubuntu_fixture(&"1".repeat(64));
        let directory = temporary_directory("expect-digest");
        let verification = PullVerification {
            signature: SignatureMode::Off,
            expect_digest: Some(("sha256".into(), "2".repeat(64))),
        };
        let failure =
            pull_with_verification("ubuntu-latest", &directory, &fetcher, false, &verification)
                .unwrap_err();
        assert_eq!(failure.code, EXIT_IMAGE_CHECKSUM);
        assert!(failure.message.contains("--expect-digest"));
        assert_eq!(*fetcher.download_count.borrow(), 0);
        fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn require_signature_fails_when_unverifiable() {
        // Signature file / key are not served by the fake fetcher, so `require`
        // must fail (also when gpg is missing) and never download the image.
        let (fetcher, _) = ubuntu_fixture(&"1".repeat(64));
        let directory = temporary_directory("require-sig");
        let verification = PullVerification {
            signature: SignatureMode::Require,
            expect_digest: None,
        };
        let failure =
            pull_with_verification("ubuntu-latest", &directory, &fetcher, false, &verification)
                .unwrap_err();
        assert_eq!(failure.code, EXIT_IMAGE_CHECKSUM, "{}", failure.message);
        assert_eq!(*fetcher.download_count.borrow(), 0);
        // Sources without a signed checksum file also fail under `require`.
        let failure = pull_with_verification(
            "talos-latest",
            &directory,
            &FakeFetcher {
                texts: HashMap::new(),
                downloads: HashMap::new(),
                download_count: RefCell::new(0),
            },
            false,
            &verification,
        )
        .unwrap_err();
        assert_ne!(failure.code, 0);
        fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn signature_specs_and_gpg_status_parsing() {
        let spec =
            signature_spec("https://cloud-images.ubuntu.com/releases/24.04/release/SHA256SUMS")
                .unwrap();
        assert!(spec.signature_url.ends_with("/SHA256SUMS.gpg"));
        assert_eq!(spec.fingerprints, &[UBUNTU_CLOUD_IMAGE_KEY]);
        assert!(
            signature_spec("https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS")
                .is_none()
        );
        assert!(
            signature_spec("https://evil.example/cloud-images.ubuntu.com/SHA256SUMS").is_none()
        );

        let good = format!(
            "[GNUPG:] GOODSIG 1A5D6C4C7DB87C81 Ubuntu\n[GNUPG:] VALIDSIG {k} 2026-11-01 0 4 0 1 10 00 {k}\n",
            k = UBUNTU_CLOUD_IMAGE_KEY
        );
        assert_eq!(
            evaluate_gpg_status(&good, &[UBUNTU_CLOUD_IMAGE_KEY]).unwrap(),
            UBUNTU_CLOUD_IMAGE_KEY
        );
        let foreign = "[GNUPG:] VALIDSIG AAAA 2026-11-01 0 4 0 1 10 00 BBBB\n";
        assert!(evaluate_gpg_status(foreign, &[UBUNTU_CLOUD_IMAGE_KEY]).is_err());
        let bad = format!("[GNUPG:] BADSIG 1A5D6C4C7DB87C81 Ubuntu\n{good}");
        assert!(evaluate_gpg_status(&bad, &[UBUNTU_CLOUD_IMAGE_KEY]).is_err());
        assert!(evaluate_gpg_status("", &[UBUNTU_CLOUD_IMAGE_KEY]).is_err());
        let revoked = good.replace("GOODSIG", "REVKEYSIG");
        assert!(evaluate_gpg_status(&revoked, &[UBUNTU_CLOUD_IMAGE_KEY]).is_err());
    }

    #[test]
    fn unknown_signature_mode_in_the_environment_is_an_error() {
        let _environment = crate::test_env::lock();
        std::env::set_var("VZCTL_IMAGE_SIGNATURE", "required");
        let mode = SignatureMode::from_env();
        std::env::remove_var("VZCTL_IMAGE_SIGNATURE");
        assert_eq!(mode.unwrap_err().code, EXIT_INVALID_INPUT);
        assert_eq!(SignatureMode::from_env().unwrap(), SignatureMode::Auto);
    }

    #[test]
    fn a_failed_relayed_command_reports_its_diagnostic() {
        let failure = run_with_progress_relay(
            Command::new("sh").args([
                "-c",
                "printf '# 12.0%%\\r' >&2; echo 'curl: (6) no such host' >&2; exit 6",
            ]),
            "Downloading…",
            EXIT_IMAGE_NETWORK,
            "download",
        )
        .unwrap_err();
        assert_eq!(failure.message, "download failed: curl: (6) no such host");
    }

    #[test]
    fn raw_pull_is_idempotent_and_resolves_alias_without_network_download() {
        static TEST_ENTRY: CatalogEntry = CatalogEntry {
            clone_safe: true,
            canonical: "test-latest",
            aliases: &["test-latest"],
            distribution: "Test",
            release: "1",
            resolver: Resolver::Static {
                url: "https://example.invalid/test.raw",
                filename: "test.raw",
                checksum: Checksum::Inline {
                    algorithm: HashAlgorithm::Sha256,
                    digest: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
                },
                format: SourceFormat::Raw,
            },
        };
        let fetcher = FakeFetcher {
            texts: HashMap::new(),
            downloads: HashMap::from([(
                "https://example.invalid/test.raw".to_string(),
                b"hello".to_vec(),
            )]),
            download_count: RefCell::new(0),
        };
        let directory = temporary_directory("idempotent");
        let source = resolve_source(&TEST_ENTRY, &fetcher).unwrap();
        fs::create_dir_all(directory.join("objects")).unwrap();
        fs::create_dir_all(directory.join("aliases")).unwrap();
        fs::create_dir_all(directory.join(".tmp")).unwrap();
        let work = directory.join(".tmp/manual");
        fs::create_dir(&work).unwrap();
        let downloaded = work.join("test.raw");
        fetcher.download(&source.url, &downloaded).unwrap();
        let normalized_digest = hash_file(&downloaded, HashAlgorithm::Sha256).unwrap();
        let relative = format!("objects/{normalized_digest}.raw");
        fs::rename(&downloaded, directory.join(&relative)).unwrap();
        let manifest = alias_manifest(&TEST_ENTRY, &source, &normalized_digest, &relative, "1");
        write_json_atomic(&directory.join("aliases/test-latest.json"), &manifest).unwrap();

        let result = unchanged_result("test-latest", &TEST_ENTRY, &source, &directory)
            .unwrap()
            .unwrap();
        assert!(result.unchanged);
        assert_eq!(*fetcher.download_count.borrow(), 1);
        assert_eq!(
            resolve_alias_pulled(&directory, "test-latest").unwrap(),
            Some(result.image_path)
        );
        fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn unsafe_alias_object_path_is_rejected() {
        let manifest = json!({ "image": { "path": "../outside.raw" } });
        assert_eq!(
            safe_object_path(&manifest).unwrap_err().code,
            EXIT_IMAGE_STATE
        );
    }

    #[test]
    fn sealing_alias_keeps_pulled_object_immutable_and_switches_resolution() {
        let directory = temporary_directory("seal-alias");
        fs::create_dir_all(directory.join("objects")).unwrap();
        fs::create_dir_all(directory.join("aliases")).unwrap();
        let object_digest = hash_file_from_bytes(b"pristine");
        let relative_object = format!("objects/{object_digest}.raw");
        let object_path = directory.join(&relative_object);
        fs::write(&object_path, b"pristine").unwrap();
        let source = ResolvedSource {
            url: "https://example.invalid/base.raw".to_string(),
            filename: "base.raw".to_string(),
            format: SourceFormat::Raw,
            algorithm: HashAlgorithm::Sha256,
            digest: object_digest.clone(),
            release: None,
        };
        let entry = CatalogEntry {
            clone_safe: true,
            canonical: "test-latest",
            aliases: &["test-latest", "test-short"],
            distribution: "Test",
            release: "1",
            resolver: Resolver::Static {
                url: "https://example.invalid/base.raw",
                filename: "base.raw",
                checksum: Checksum::Inline {
                    algorithm: HashAlgorithm::Sha256,
                    digest: "d4f1f7ac9b3e3a79ef3f9db6e94802c5909364e92b413fbe33f97276f61d2b3c",
                },
                format: SourceFormat::Raw,
            },
        };
        let manifest = alias_manifest(&entry, &source, &object_digest, &relative_object, "1");
        for alias in entry.aliases {
            write_json_atomic(
                &directory.join("aliases").join(format!("{alias}.json")),
                &manifest,
            )
            .unwrap();
        }

        let sealed = prepare_alias_for_seal(&directory, "test-short", "v1", false)
            .unwrap()
            .unwrap()
            .path;
        assert_eq!(fs::read(&sealed).unwrap(), b"pristine");
        assert_eq!(sealed, directory.join("sealed/test-latest@v1.raw"));
        fs::write(&sealed, b"sealed-and-cleaned").unwrap();
        let marker = directory.join("test.sealed.json");
        fs::write(&marker, b"{}").unwrap();
        mark_aliases_sealed(&directory, &sealed, &marker, "v1", None).unwrap();

        assert_eq!(fs::read(&object_path).unwrap(), b"pristine");
        assert_eq!(
            resolve_alias_pulled(&directory, "test-latest").unwrap(),
            Some(object_path.clone())
        );
        assert_eq!(
            resolve_alias_tag(&directory, "test-latest", "v1").unwrap(),
            Some(sealed.clone())
        );
        assert_eq!(
            resolve_alias_tag(&directory, "test-short", "v1").unwrap(),
            Some(sealed)
        );
        let manifest: Value =
            serde_json::from_slice(&fs::read(directory.join("aliases/test-latest.json")).unwrap())
                .unwrap();
        assert_eq!(manifest["sealed"], true);
        assert_eq!(manifest["image"]["sha256"], object_digest);
        assert_eq!(
            manifest["tags"]["v1"]["sealed_image"]["sha256"],
            hash_file_from_bytes(b"sealed-and-cleaned")
        );
        assert!(tagged_seal_ready(&directory, "test-latest", "v1").unwrap());
        let unchanged = unchanged_result("test-latest", &entry, &source, &directory)
            .unwrap()
            .unwrap();
        assert!(unchanged.sealed);
        assert_eq!(unchanged.image_path, object_path);
        fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn a_new_pull_keeps_tagged_products() {
        let previous = json!({
            "image": {"path": "objects/old.raw"},
            "sealed": true,
            "sealed_image": {"path": "sealed/test@v1.raw"},
            "tags": {"v1": {"sealed": true, "sealed_image": {"path": "sealed/test@v1.raw"}}},
        });
        let fresh = json!({"image": {"path": "objects/new.raw"}, "sealed": false, "tags": {}});
        let merged = keep_tagged_products(fresh.clone(), Some(&previous));
        assert_eq!(merged["image"]["path"], "objects/new.raw");
        assert_eq!(merged["tags"]["v1"]["sealed"], true);
        assert_eq!(merged["sealed"], true);
        assert_eq!(keep_tagged_products(fresh.clone(), None), fresh);
    }

    #[test]
    fn tagged_seal_ready_and_already_baked_are_per_tag() {
        let directory = temporary_directory("tag-ready");
        fs::create_dir_all(directory.join("objects")).unwrap();
        fs::create_dir_all(directory.join("aliases")).unwrap();
        fs::create_dir_all(directory.join("baked")).unwrap();
        fs::create_dir_all(directory.join("sealed")).unwrap();
        let object_digest = hash_file_from_bytes(b"object");
        let relative_object = format!("objects/{object_digest}.raw");
        fs::write(directory.join(&relative_object), b"object").unwrap();
        let baked = directory.join("baked/test-latest@v1.raw");
        fs::write(&baked, b"baked").unwrap();
        let sealed = directory.join("sealed/test-latest@v1.raw");
        fs::write(&sealed, b"sealed").unwrap();
        let marker = directory.join("test-v1.sealed.json");
        fs::write(&marker, b"{}").unwrap();
        write_json_atomic(
            &directory.join("aliases/test-latest.json"),
            &json!({
                "apiVersion": "vzctl.dev/image-alias/v1",
                "canonical_alias": "test-latest",
                "aliases": ["test-latest"],
                "distribution": "Test",
                "release": "1",
                "architecture": "arm64",
                "sealed": true,
                "tags": {
                    "v1": {
                        "baked": true,
                        "sealed": true,
                        "baked_image": {
                            "path": "baked/test-latest@v1.raw",
                            "format": "raw",
                            "sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                            "agent_version": "9.9.9",
                        },
                        "sealed_image": {
                            "path": "sealed/test-latest@v1.raw",
                            "format": "raw",
                            "sha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
                            "marker": marker,
                        }
                    }
                },
                "source": {
                    "url": "https://example.invalid/base.raw",
                    "filename": "base.raw",
                    "format": "raw",
                    "algorithm": "sha256",
                    "digest": object_digest,
                },
                "image": {
                    "path": relative_object,
                    "format": "raw",
                    "sha256": object_digest,
                },
            }),
        )
        .unwrap();

        assert!(tagged_seal_ready(&directory, "test-latest", "v1").unwrap());
        assert!(!tagged_seal_ready(&directory, "test-latest", "v2").unwrap());
        let baked_hit = already_baked(&directory, "test-latest", "v1", "9.9.9")
            .unwrap()
            .unwrap();
        assert!(baked_hit.unchanged);
        assert_eq!(baked_hit.tag, "v1");
        assert!(already_baked(&directory, "test-latest", "v2", "9.9.9")
            .unwrap()
            .is_none());
        assert!(already_baked(&directory, "test-latest", "v1", "0.0.1")
            .unwrap()
            .is_none());
        // A loose raw file is not a registered artifact pin.
        fs::write(directory.join("sealed/test-latest@v2.raw"), b"orphan").unwrap();
        assert!(!tagged_seal_ready(&directory, "test-latest", "v2").unwrap());
        // Missing seal prerequisites must not be mistaken for a reusable pin.
        fs::remove_file(&marker).unwrap();
        assert!(!tagged_seal_ready(&directory, "test-latest", "v1").unwrap());
        fs::write(&marker, b"{}").unwrap();
        fs::remove_file(&sealed).unwrap();
        assert!(!tagged_seal_ready(&directory, "test-latest", "v1").unwrap());
        fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn prepare_alias_for_bake_allows_stale_sealed_toolkit() {
        let directory = temporary_directory("rebake-stale");
        fs::create_dir_all(directory.join("objects")).unwrap();
        fs::create_dir_all(directory.join("aliases")).unwrap();
        fs::create_dir_all(directory.join("sealed")).unwrap();
        let object_digest = hash_file_from_bytes(b"object");
        let relative_object = format!("objects/{object_digest}.raw");
        fs::write(directory.join(&relative_object), b"object").unwrap();
        let marker = directory.join("test-v1.sealed.json");
        fs::write(&marker, b"{}").unwrap();
        write_json_atomic(
            &directory.join("aliases/test-latest.json"),
            &json!({
                "apiVersion": "vzctl.dev/image-alias/v1",
                "canonical_alias": "test-latest",
                "aliases": ["test-latest"],
                "distribution": "Test",
                "release": "1",
                "architecture": "arm64",
                "tags": {
                    "v1": {
                        "baked": true,
                        "sealed": true,
                        "baked_image": {
                            "path": "baked/test-latest@v1.raw",
                            "format": "raw",
                            "sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                            "agent_version": "0.1.0",
                        },
                        "sealed_image": {
                            "path": "sealed/test-latest@v1.raw",
                            "format": "raw",
                            "sha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
                            "marker": marker,
                        }
                    }
                },
                "image": {
                    "path": relative_object,
                    "format": "raw",
                    "sha256": object_digest,
                },
            }),
        )
        .unwrap();
        assert!(prepare_alias_for_bake(&directory, "test-latest", "v1", "0.1.7", false).is_ok());
        assert!(prepare_alias_for_bake(&directory, "test-latest", "v1", "0.1.0", false).is_err());
        fs::create_dir_all(directory.join("baked")).unwrap();
        let previous = directory.join("baked/test-latest@v1.raw");
        fs::write(&previous, b"previous bake").unwrap();
        let target =
            prepare_alias_for_bake(&directory, "test-latest", "v1", "0.1.0", true).unwrap();
        assert_eq!(target.destination, previous);
        assert_eq!(fs::read(&target.work).unwrap(), b"object");
        assert_eq!(fs::read(&previous).unwrap(), b"previous bake");
        fs::remove_dir_all(directory).unwrap();
    }

    fn hash_file_from_bytes(bytes: &[u8]) -> String {
        let mut hasher = Sha256::new();
        hasher.update(bytes);
        hex::encode(hasher.finalize())
    }

    #[test]
    fn list_empty_store_returns_catalog() {
        let directory = std::env::temp_dir().join(format!(
            "vzctl-image-list-empty-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&directory).unwrap();
        let result = list(&directory).unwrap();
        assert!(result.images.is_empty());
        assert!(!result.catalog.is_empty());
        assert_eq!(result.catalog.len(), CATALOG.len());
        assert!(result
            .catalog
            .iter()
            .any(|entry| entry.alias == "ubuntu-latest"));
        fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn list_reads_local_alias_manifests() {
        let directory = std::env::temp_dir().join(format!(
            "vzctl-image-list-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let aliases = directory.join("aliases");
        fs::create_dir_all(&aliases).unwrap();
        let object = directory
            .join("objects/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.raw");
        fs::create_dir_all(object.parent().unwrap()).unwrap();
        fs::write(&object, b"raw").unwrap();
        let baked = directory.join("baked/ubuntu-latest@v1.raw");
        fs::create_dir_all(baked.parent().unwrap()).unwrap();
        fs::write(&baked, b"baked").unwrap();
        write_json_atomic(
            &aliases.join("ubuntu-latest.json"),
            &json!({
                "apiVersion": "vzctl.dev/image-alias/v1",
                "canonical_alias": "ubuntu-latest",
                "aliases": ["ubuntu-latest"],
                "distribution": "Ubuntu",
                "release": "26.04 LTS",
                "architecture": "arm64",
                "sealed": false,
                "source": {
                    "url": "https://example.test/ubuntu.img",
                    "filename": "ubuntu.img",
                    "format": "qcow2",
                    "algorithm": "sha256",
                    "digest": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                },
                "image": {
                    "path": "objects/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.raw",
                    "format": "raw",
                    "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                },
                "tags": {
                    "v1": {
                        "baked": true,
                        "baked_image": {
                            "path": "baked/ubuntu-latest@v1.raw",
                            "format": "raw",
                            "sha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
                            "agent_version": "1.2.3",
                        },
                    }
                },
            }),
        )
        .unwrap();

        let result = list(&directory).unwrap();
        assert_eq!(result.images.len(), 1);
        let image = &result.images[0];
        assert_eq!(image.alias, "ubuntu-latest");
        assert!(image.baked);
        assert!(!image.sealed);
        assert_eq!(image.agent_version.as_deref(), Some("1.2.3"));
        assert_eq!(image.path, baked);
        assert_eq!(image.tags.len(), 1);
        assert_eq!(image.tags[0].tag, "v1");
        assert_eq!(
            image.sha256,
            "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
        );
        assert!(!result.catalog.is_empty());
        fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn list_reads_dotted_version_alias_manifests() {
        let directory = std::env::temp_dir().join(format!(
            "vzctl-image-list-dotted-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let aliases = directory.join("aliases");
        fs::create_dir_all(&aliases).unwrap();
        write_json_atomic(
            &aliases.join("ubuntu-24.04.json"),
            &json!({
                "apiVersion": "vzctl.dev/image-alias/v1",
                "canonical_alias": "ubuntu-24.04",
                "aliases": ["ubuntu-24.04"],
                "distribution": "Ubuntu",
                "release": "24.04 LTS",
                "architecture": "arm64",
                "sealed": false,
                "source": {
                    "url": "https://example.test/ubuntu.img",
                    "filename": "ubuntu.img",
                    "format": "qcow2",
                    "algorithm": "sha256",
                    "digest": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
                },
                "image": {
                    "path": "objects/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.raw",
                    "format": "raw",
                    "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                },
            }),
        )
        .unwrap();

        let result = list(&directory).unwrap();
        assert_eq!(result.images.len(), 1);
        assert_eq!(result.images[0].alias, "ubuntu-24.04");
        fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn progress_env_enabled_accepts_truthy_values() {
        // Isolate from ambient env in the test process.
        let _env = crate::test_env::lock();
        let previous = std::env::var_os("VZCTL_PROGRESS");
        std::env::remove_var("VZCTL_PROGRESS");
        assert!(!progress_env_enabled());
        std::env::set_var("VZCTL_PROGRESS", "1");
        assert!(progress_env_enabled());
        std::env::set_var("VZCTL_PROGRESS", "false");
        assert!(!progress_env_enabled());
        std::env::set_var("VZCTL_PROGRESS", "yes");
        assert!(progress_env_enabled());
        match previous {
            Some(value) => std::env::set_var("VZCTL_PROGRESS", value),
            None => std::env::remove_var("VZCTL_PROGRESS"),
        }
    }

    #[test]
    fn parse_progress_percent_reads_curl_and_qemu_meters() {
        assert_eq!(parse_progress_percent("#  12.4%"), Some(12));
        assert_eq!(
            parse_progress_percent(
                "######################################################################## 100.0%"
            ),
            Some(100)
        );
        assert_eq!(parse_progress_percent("    (0.00/100%)"), Some(0));
        assert_eq!(parse_progress_percent("    (30.00/100%)"), Some(30));
        assert_eq!(parse_progress_percent("    (99.91/100%)"), Some(99));
        assert_eq!(parse_progress_percent("no meter"), None);
    }

    #[test]
    #[ignore = "requires upstream network access; no image payloads are downloaded"]
    fn live_catalog_metadata_resolves_every_alias() {
        for entry in CATALOG {
            let source = resolve_source(entry, &CurlFetcher::new())
                .unwrap_or_else(|error| panic!("{}: {}", entry.canonical, error.message));
            validate_digest_text(source.algorithm, &source.digest).unwrap();
            assert!(source.url.starts_with("https://"), "{}", entry.canonical);
        }
    }
}
