//! macOS Keychain trust for the local root, matched by exact SHA-256 fingerprint.
use super::*;
use x509_parser::parse_x509_certificate;

/// Common name of every vzctl local root (see `ensure_ca`).
pub(super) const CA_COMMON_NAME: &str = "vzctl Local CA";

/// SHA-256 fingerprints (lowercase hex) listed by `security find-certificate -Z`.
pub(super) fn listed_fingerprints(find_output: &str) -> Vec<String> {
    find_output
        .lines()
        .filter_map(|line| line.trim().strip_prefix("SHA-256 hash:"))
        .map(|hash| hash.trim().to_ascii_lowercase())
        .collect()
}

/// Fingerprints of keychain roots that are superseded by `current_pem`: same
/// public key (a profile upgrade keeps the key) but a different certificate.
/// Unrelated certificates with the same name are never selected.
pub(super) fn superseded_roots(
    current_pem: &str,
    keychain_pems: &str,
) -> Result<Vec<String>, String> {
    let current_der = pem::parse(current_pem)
        .map_err(|_| "invalid CA certificate PEM")?
        .into_contents();
    let (_, current) =
        parse_x509_certificate(&current_der).map_err(|_| "invalid CA certificate")?;
    let current_fingerprint = fingerprint_pem(current_pem);
    let mut superseded = Vec::new();
    for item in pem::parse_many(keychain_pems).map_err(|_| "invalid keychain PEM output")? {
        let der = item.into_contents();
        let Ok((_, cert)) = parse_x509_certificate(&der) else {
            continue;
        };
        let fingerprint: String = Sha256::digest(&der)
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        if cert.public_key().raw == current.public_key().raw && fingerprint != current_fingerprint {
            superseded.push(fingerprint);
        }
    }
    Ok(superseded)
}

/// True when a keychain in the search list holds the root with `fingerprint`.
pub(super) fn holds_fingerprint(fingerprint: &str) -> bool {
    security(&["find-certificate", "-a", "-c", CA_COMMON_NAME, "-Z"])
        .map(|output| listed_fingerprints(&output).contains(&fingerprint.to_ascii_lowercase()))
        .unwrap_or(false)
}

/// Removes superseded vzctl roots (and their user trust settings) from the
/// login keychain. The keychain keys certificates by issuer and serial, so a
/// superseded root left in place can shadow the current one.
pub(super) fn remove_superseded(current_pem: &str) -> Result<Vec<String>, String> {
    let keychain = login_keychain();
    let pems = security(&[
        "find-certificate",
        "-a",
        "-c",
        CA_COMMON_NAME,
        "-p",
        &keychain,
    ])
    .unwrap_or_default();
    let superseded = superseded_roots(current_pem, &pems)?;
    for fingerprint in &superseded {
        security(&["delete-certificate", "-Z", fingerprint, "-t", &keychain])
            .map_err(|error| format!("remove superseded CA {fingerprint}: {error}"))?;
    }
    Ok(superseded)
}

pub(super) fn login_keychain() -> String {
    format!(
        "{}/Library/Keychains/login.keychain-db",
        std::env::var("HOME").unwrap_or_else(|_| "/".into())
    )
}

fn security(args: &[&str]) -> Result<String, String> {
    let output = Command::new("security")
        .args(args)
        .output()
        .map_err(|error| format!("security: {error}"))?;
    if !output.status.success() {
        return Err(String::from_utf8_lossy(&output.stderr).trim().to_string());
    }
    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use rcgen::SerialNumber;

    fn root(key: &KeyPair, serial: u8) -> String {
        let mut params = CertificateParams::new(Vec::<String>::new()).unwrap();
        params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        params
            .distinguished_name
            .push(DnType::CommonName, CA_COMMON_NAME);
        params.serial_number = Some(SerialNumber::from(vec![serial]));
        params.self_signed(key).unwrap().pem()
    }

    #[test]
    fn listed_fingerprints_reads_sha256_lines_only() {
        let output = "SHA-256 hash: BDE086A2\nSHA-1 hash: 6B6BEC5D\nkeychain: \"login\"\nSHA-256 hash: 5FBF9DB3\n";
        assert_eq!(listed_fingerprints(output), ["bde086a2", "5fbf9db3"]);
    }

    #[test]
    fn superseded_roots_select_same_key_with_other_fingerprint_only() {
        let key = KeyPair::generate().unwrap();
        let old = root(&key, 1);
        let current = root(&key, 2);
        let unrelated = root(&KeyPair::generate().unwrap(), 1);
        let keychain = format!("{old}{current}{unrelated}");
        assert_eq!(
            superseded_roots(&current, &keychain).unwrap(),
            [fingerprint_pem(&old)]
        );
        assert!(superseded_roots(&current, "").unwrap().is_empty());
    }
}
