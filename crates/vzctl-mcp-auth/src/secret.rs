//! Secret generation and hashing.

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use sha2::{Digest, Sha256};
use std::fs::File;
use std::io::{self, Read};

/// Prefix that makes leaked vzctl MCP secrets easy to recognise and scan for.
pub(crate) const SECRET_PREFIX: &str = "vzmcp_";

/// Generates a new bearer secret with 256 bits of entropy.
pub(crate) fn new_secret() -> io::Result<String> {
    let bytes = random_bytes::<32>()?;
    Ok(format!("{SECRET_PREFIX}{}", URL_SAFE_NO_PAD.encode(bytes)))
}

/// Generates a short public token id such as `t_1a2b3c4d`.
pub(crate) fn new_token_id() -> io::Result<String> {
    Ok(format!("t_{}", hex(&random_bytes::<4>()?)))
}

/// Returns the lowercase hex SHA-256 digest of a secret.
pub(crate) fn digest(secret: &str) -> String {
    hex(&Sha256::digest(secret.as_bytes()))
}

/// Compares two digests without short-circuiting on the first difference.
pub(crate) fn digests_equal(left: &str, right: &str) -> bool {
    left.len() == right.len()
        && left
            .bytes()
            .zip(right.bytes())
            .fold(0u8, |acc, (a, b)| acc | (a ^ b))
            == 0
}

fn random_bytes<const N: usize>() -> io::Result<[u8; N]> {
    let mut bytes = [0u8; N];
    File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    Ok(bytes)
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn secrets_are_prefixed_and_unique() {
        let first = new_secret().unwrap();
        let second = new_secret().unwrap();
        assert!(first.starts_with(SECRET_PREFIX));
        assert_eq!(first.len(), SECRET_PREFIX.len() + 43);
        assert_ne!(first, second);
    }

    #[test]
    fn digest_comparison_is_exact() {
        let value = digest("vzmcp_abc");
        assert!(digests_equal(&value, &digest("vzmcp_abc")));
        assert!(!digests_equal(&value, &digest("vzmcp_abd")));
        assert!(!digests_equal(&value, "short"));
    }
}
