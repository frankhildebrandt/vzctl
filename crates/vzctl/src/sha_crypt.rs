//! SHA-512-crypt (`$6$`, Drepper "Unix crypt using SHA-256 and SHA-512")
//! for cloud-init `chpasswd` hashes, built on the existing `sha2` dependency.

use sha2::{Digest, Sha512};
use std::fs::File;
use std::io::Read;

const ALPHABET: &[u8; 64] = b"./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
const DEFAULT_ROUNDS: usize = 5000;
const SALT_LEN: usize = 16;

/// Hash `password` with a fresh random 16-char salt (default 5000 rounds).
pub(crate) fn sha512_crypt(password: &str) -> Result<String, String> {
    let mut random = [0u8; SALT_LEN];
    File::open("/dev/urandom")
        .and_then(|mut file| file.read_exact(&mut random))
        .map_err(|error| format!("cannot read /dev/urandom: {error}"))?;
    let salt: String = random
        .iter()
        .map(|byte| ALPHABET[(*byte as usize) % 64] as char)
        .collect();
    Ok(sha512_crypt_with_salt(password.as_bytes(), salt.as_bytes()))
}

pub(crate) fn sha512_crypt_with_salt(key: &[u8], salt: &[u8]) -> String {
    let salt = &salt[..salt.len().min(SALT_LEN)];

    let mut alt = Sha512::new();
    alt.update(key);
    alt.update(salt);
    alt.update(key);
    let alt_result = alt.finalize();

    let mut ctx = Sha512::new();
    ctx.update(key);
    ctx.update(salt);
    let mut remaining = key.len();
    while remaining > 64 {
        ctx.update(alt_result);
        remaining -= 64;
    }
    ctx.update(&alt_result[..remaining]);
    let mut bits = key.len();
    while bits > 0 {
        if bits & 1 != 0 {
            ctx.update(alt_result);
        } else {
            ctx.update(key);
        }
        bits >>= 1;
    }
    let mut result = ctx.finalize();

    let mut dp = Sha512::new();
    for _ in 0..key.len() {
        dp.update(key);
    }
    let dp = dp.finalize();
    let p_bytes: Vec<u8> = dp.iter().copied().cycle().take(key.len()).collect();

    let mut ds = Sha512::new();
    for _ in 0..(16 + result[0] as usize) {
        ds.update(salt);
    }
    let ds = ds.finalize();
    let s_bytes: Vec<u8> = ds.iter().copied().cycle().take(salt.len()).collect();

    for round in 0..DEFAULT_ROUNDS {
        let mut ctx = Sha512::new();
        if round & 1 != 0 {
            ctx.update(&p_bytes);
        } else {
            ctx.update(result);
        }
        if round % 3 != 0 {
            ctx.update(&s_bytes);
        }
        if round % 7 != 0 {
            ctx.update(&p_bytes);
        }
        if round & 1 != 0 {
            ctx.update(result);
        } else {
            ctx.update(&p_bytes);
        }
        result = ctx.finalize();
    }

    const ORDER: [(usize, usize, usize); 21] = [
        (0, 21, 42),
        (22, 43, 1),
        (44, 2, 23),
        (3, 24, 45),
        (25, 46, 4),
        (47, 5, 26),
        (6, 27, 48),
        (28, 49, 7),
        (50, 8, 29),
        (9, 30, 51),
        (31, 52, 10),
        (53, 11, 32),
        (12, 33, 54),
        (34, 55, 13),
        (56, 14, 35),
        (15, 36, 57),
        (37, 58, 16),
        (59, 17, 38),
        (18, 39, 60),
        (40, 61, 19),
        (62, 20, 41),
    ];
    let mut out = String::with_capacity(3 + salt.len() + 1 + 86);
    out.push_str("$6$");
    out.push_str(&String::from_utf8_lossy(salt));
    out.push('$');
    let mut encode = |b2: u8, b1: u8, b0: u8, count: usize| {
        let mut word = ((b2 as u32) << 16) | ((b1 as u32) << 8) | b0 as u32;
        for _ in 0..count {
            out.push(ALPHABET[(word & 0x3f) as usize] as char);
            word >>= 6;
        }
    };
    for (a, b, c) in ORDER {
        encode(result[a], result[b], result[c], 4);
    }
    encode(0, 0, result[63], 2);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_reference_vectors() {
        // Test vectors from the SHA-crypt specification (default rounds).
        assert_eq!(
            sha512_crypt_with_salt(b"Hello world!", b"saltstring"),
            "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1"
        );
        // Cross-checked with `openssl passwd -6 -salt …` (OpenSSL 3+/4).
        assert_eq!(
            sha512_crypt_with_salt(b"Hello world!", b"saltstringsaltstring"),
            "$6$saltstringsaltst$e.3mR68CqZEpesEX1HlFZT6sEanSOjM/b5UoDyDo00a8syek2cJldMjrbtKP86.FJvzluVR7nc3DNzelAwTxj."
        );
        assert_eq!(
            sha512_crypt_with_salt(
                b"we have a short salt string but not a short password, more than sixty-four bytes long",
                b"abcdefgh12345678"
            ),
            "$6$abcdefgh12345678$CsOuVOWHM20tzzH09LwpBamWTmWGZjIqxkAbNUZQXyKlDFoRwQp5W4kgKVyrJKRCVo5Rm7gTETvMODPe0oyPr0"
        );
        assert_eq!(
            sha512_crypt_with_salt(b"a", b"x"),
            "$6$x$6Zqbz8j5rMHIeJ1ujjjFXuZXSa/VORj.fVUEQcJc.rjR9.wCKlhZuymRQLtIEzcxNmqwX/fRNvM45BbvFayY51"
        );
    }

    #[test]
    fn random_salt_hashes_differ_and_have_crypt_shape() {
        let first = sha512_crypt("pw").unwrap();
        let second = sha512_crypt("pw").unwrap();
        assert_ne!(first, second);
        assert!(first.starts_with("$6$"));
        let parts: Vec<&str> = first.split('$').collect();
        assert_eq!(parts.len(), 4);
        assert_eq!(parts[2].len(), 16);
        assert_eq!(parts[3].len(), 86);
    }
}
