//! Checksum-file signature verification (gpg) for `image pull`.
use super::*;
use crate::exit::{EXIT_IMAGE_CHECKSUM, EXIT_INVALID_INPUT};
use crate::failure::Failure;
use catalog::HashAlgorithm;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

/// How strictly `image pull` checks the OpenPGP signature of upstream
/// checksum files (F68). `auto` verifies whenever `gpg` is installed and a
/// signing key is pinned for the source, `require` fails otherwise.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub enum SignatureMode {
    #[default]
    Auto,
    Require,
    Off,
}

impl SignatureMode {
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "auto" => Some(Self::Auto),
            "require" => Some(Self::Require),
            "off" => Some(Self::Off),
            _ => None,
        }
    }

    /// `VZCTL_IMAGE_SIGNATURE=auto|require|off` (default auto).
    ///
    /// Unknown values fail instead of silently weakening `require`.
    pub fn from_env() -> Result<Self, Failure> {
        let value = std::env::var("VZCTL_IMAGE_SIGNATURE").unwrap_or_default();
        match value.trim() {
            "" => Ok(Self::default()),
            value => Self::parse(value).ok_or_else(|| {
                Failure::new(
                    EXIT_INVALID_INPUT,
                    format!("VZCTL_IMAGE_SIGNATURE must be auto, require or off, not {value:?}"),
                )
            }),
        }
    }
}

/// Extra verification for `image pull`: signature mode + optional pinned digest.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct PullVerification {
    pub signature: SignatureMode,
    /// `(algorithm, lowercase hex)` from `--expect-digest sha256:<hex>`.
    pub expect_digest: Option<(String, String)>,
}

impl PullVerification {
    pub fn parse_expect_digest(value: &str) -> Result<(String, String), String> {
        let (algorithm, digest) = value
            .split_once(':')
            .ok_or_else(|| "--expect-digest needs sha256:<hex> or sha512:<hex>".to_string())?;
        let algorithm = match algorithm {
            "sha256" => HashAlgorithm::Sha256,
            "sha512" => HashAlgorithm::Sha512,
            other => return Err(format!("unsupported digest algorithm {other:?}")),
        };
        let digest = digest.to_ascii_lowercase();
        if digest.len() != algorithm.hex_len() || !digest.chars().all(|c| c.is_ascii_hexdigit()) {
            return Err(format!("invalid {} digest", algorithm.name()));
        }
        Ok((algorithm.name().to_string(), digest))
    }

    pub(super) fn expected(&self) -> Option<(HashAlgorithm, &str)> {
        self.expect_digest.as_ref().map(|(algorithm, digest)| {
            let algorithm = if algorithm == "sha512" {
                HashAlgorithm::Sha512
            } else {
                HashAlgorithm::Sha256
            };
            (algorithm, digest.as_str())
        })
    }
}

/// OpenPGP signing keys pinned per checksum source. Only sources whose key
/// fingerprint has been verified are listed; everything else relies on HTTPS +
/// the upstream checksum (see docs/images/pull-contract-v1.md).
pub(super) struct SignatureSpec {
    /// Detached ASCII-armored signature for the checksum file.
    pub(super) signature_url: String,
    /// Accepted primary-key fingerprints (uppercase hex, no spaces).
    pub(super) fingerprints: &'static [&'static str],
}

/// Ubuntu Cloud Image Builder (Canonical Internal Cloud Image Builder)
/// <ubuntu-cloudbuilder-noreply@canonical.com>; issuer fingerprint confirmed
/// from the published `SHA256SUMS.gpg` (2026-11-28).
pub(super) const UBUNTU_CLOUD_IMAGE_KEY: &str = "D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81";
const KEYSERVER_LOOKUP: &str =
    "https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0x";

pub(super) fn signature_spec(checksum_url: &str) -> Option<SignatureSpec> {
    if checksum_url.starts_with("https://cloud-images.ubuntu.com/")
        && checksum_url.ends_with("/SHA256SUMS")
    {
        return Some(SignatureSpec {
            signature_url: format!("{checksum_url}.gpg"),
            fingerprints: &[UBUNTU_CLOUD_IMAGE_KEY],
        });
    }
    None
}

fn find_gpg() -> Option<PathBuf> {
    let mut candidates: Vec<PathBuf> = std::env::var_os("PATH")
        .map(|path| {
            std::env::split_paths(&path)
                .map(|dir| dir.join("gpg"))
                .collect()
        })
        .unwrap_or_default();
    candidates.push(PathBuf::from("/opt/homebrew/bin/gpg"));
    candidates.push(PathBuf::from("/usr/local/bin/gpg"));
    candidates.push(PathBuf::from("/usr/local/MacGPG2/bin/gpg"));
    candidates.into_iter().find(|path| path.is_file())
}

/// Parse `gpg --status-fd` output: the primary fingerprint for a good signature
/// by a pinned key, `Err` for a bad signature or a revoked or unpinned signer.
pub(super) fn evaluate_gpg_status(status: &str, pinned: &[&str]) -> Result<String, String> {
    let reports = |keyword: &str| {
        status
            .lines()
            .any(|line| line.split_whitespace().nth(1) == Some(keyword))
    };
    if reports("BADSIG") || reports("ERRSIG") {
        return Err("checksum signature is BAD".into());
    }
    if reports("REVKEYSIG") {
        return Err("checksum signing key is revoked".into());
    }
    let valid = status
        .lines()
        .find_map(|line| line.strip_prefix("[GNUPG:] VALIDSIG "))
        .ok_or_else(|| "no valid signature in gpg output".to_string())?;
    let fields: Vec<&str> = valid.split_whitespace().collect();
    let signing = fields.first().copied().unwrap_or("");
    let primary = fields.last().copied().unwrap_or("");
    if pinned
        .iter()
        .any(|fpr| fpr.eq_ignore_ascii_case(signing) || fpr.eq_ignore_ascii_case(primary))
    {
        Ok(primary.to_ascii_uppercase())
    } else {
        Err(format!("checksum signed by unpinned key {primary}"))
    }
}

/// Verify the checksum text against its detached signature with a throwaway
/// GNUPGHOME. Returns the `checksum_trust` text of the pull result.
pub(super) fn verify_checksum_signature(
    fetcher: &dyn Fetcher,
    checksum_url: &str,
    checksum_text: &str,
    work_root: &Path,
    mode: SignatureMode,
) -> Result<String, Failure> {
    if mode == SignatureMode::Off {
        return Ok("off".into());
    }
    let unverified = |reason: String| -> Result<String, Failure> {
        if mode == SignatureMode::Require {
            Err(Failure::new(
                EXIT_IMAGE_CHECKSUM,
                format!("signature required but not verified: {reason}"),
            ))
        } else {
            eprintln!("warning: checksum signature not verified ({reason}); integrity relies on HTTPS + upstream checksum");
            Ok(format!("unverified: {reason}"))
        }
    };
    let Some(spec) = signature_spec(checksum_url) else {
        // Expected for most distributions; reported in the result, not warned.
        if mode == SignatureMode::Require {
            return unverified("no pinned signing key for this source".into());
        }
        return Ok("unverified: no pinned signing key for this source".into());
    };
    let Some(gpg) = find_gpg() else {
        return unverified("gpg not installed".into());
    };
    let signature = match fetcher.text(&spec.signature_url) {
        Ok(text) => text,
        Err(failure) => return unverified(failure.message),
    };
    let mut key_material = String::new();
    for fpr in spec.fingerprints {
        match fetcher.text(&format!("{KEYSERVER_LOOKUP}{fpr}")) {
            Ok(text) => key_material.push_str(&text),
            Err(failure) => {
                return unverified(format!("cannot fetch signing key: {}", failure.message))
            }
        }
    }
    let gnupg_home = tempfile::Builder::new()
        .prefix("gpg-")
        .tempdir_in(work_root)
        .map_err(state_error)?;
    let home = gnupg_home.path();
    let data = home.join("checksums");
    let sig = home.join("checksums.asc");
    let key = home.join("key.asc");
    fs::write(&data, checksum_text).map_err(state_error)?;
    fs::write(&sig, &signature).map_err(state_error)?;
    fs::write(&key, &key_material).map_err(state_error)?;
    let import = Command::new(&gpg)
        .arg("--homedir")
        .arg(home)
        .args(["--batch", "--quiet", "--import"])
        .arg(&key)
        .output()
        .map_err(|error| Failure::new(EXIT_IMAGE_CHECKSUM, format!("gpg import: {error}")))?;
    if !import.status.success() {
        return unverified("cannot import pinned signing key".into());
    }
    let verify = Command::new(&gpg)
        .arg("--homedir")
        .arg(home)
        .args(["--batch", "--status-fd", "1", "--verify"])
        .arg(&sig)
        .arg(&data)
        .output()
        .map_err(|error| Failure::new(EXIT_IMAGE_CHECKSUM, format!("gpg verify: {error}")))?;
    match evaluate_gpg_status(&String::from_utf8_lossy(&verify.stdout), spec.fingerprints) {
        Ok(fpr) => Ok(format!("verified: {fpr}")),
        // A cryptographically bad or foreign signature always fails.
        Err(message) => Err(Failure::new(
            EXIT_IMAGE_CHECKSUM,
            format!("checksum signature verification failed for {checksum_url}: {message}"),
        )),
    }
}
