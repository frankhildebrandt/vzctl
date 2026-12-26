//! Persistent token store at `$VZCTL_STATE_DIR/mcp/tokens.json` (0600).

use crate::secret::{digest, digests_equal, new_secret, new_token_id, SECRET_PREFIX};
use crate::{Scope, StackTarget};
use serde::{Deserialize, Serialize};
use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

const FILE_VERSION: u32 = 1;
const MAX_NAME_LEN: usize = 64;

/// Public metadata of a stored token. The secret itself is never persisted.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TokenRecord {
    pub id: String,
    pub name: String,
    pub scope: Scope,
    pub created_unix: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_unix: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target: Option<StackTarget>,
    sha256: String,
}

impl TokenRecord {
    pub fn restricted(&self) -> bool {
        self.target.is_some() || self.expires_unix.is_some()
    }

    fn valid_at(&self, now: u64) -> bool {
        !self.restricted()
            || (self.scope == Scope::Read
                && self
                    .expires_unix
                    .is_none_or(|end| now >= self.created_unix && now < end))
    }
}

/// A freshly created token including its one-time visible secret.
#[derive(Clone)]
pub struct IssuedToken {
    pub record: TokenRecord,
    pub secret: String,
}

/// Errors returned by token store mutations.
#[derive(Debug)]
pub enum StoreError {
    /// Invalid caller input (name, id).
    Invalid(String),
    /// Unknown token id.
    NotFound(String),
    /// Filesystem or encoding failure.
    Io(io::Error),
}

impl fmt::Display for StoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            StoreError::Invalid(message) => f.write_str(message),
            StoreError::NotFound(id) => write!(f, "unknown MCP token: {id}"),
            StoreError::Io(error) => write!(f, "MCP token store: {error}"),
        }
    }
}

impl std::error::Error for StoreError {}

impl From<io::Error> for StoreError {
    fn from(error: io::Error) -> Self {
        StoreError::Io(error)
    }
}

#[derive(Default, Serialize, Deserialize)]
struct TokenFile {
    version: u32,
    tokens: Vec<TokenRecord>,
}

/// File-backed token store. Every call re-reads the file so revocations apply immediately.
#[derive(Clone)]
pub struct TokenStore {
    path: PathBuf,
    clock: Arc<dyn Fn() -> u64 + Send + Sync>,
}

impl TokenStore {
    /// Opens the store at an explicit path.
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self {
            path: path.into(),
            clock: Arc::new(now_unix),
        }
    }

    /// Alternate time source for deterministic expiry tests.
    pub fn with_clock(mut self, clock: impl Fn() -> u64 + Send + Sync + 'static) -> Self {
        self.clock = Arc::new(clock);
        self
    }

    /// Opens the store under the vzctl state directory (`VZCTL_STATE_DIR` aware).
    pub fn open_default() -> Self {
        Self::new(state_dir().join("mcp").join("tokens.json"))
    }

    /// Path of the backing JSON file.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Lists all tokens ordered by creation time.
    pub fn list(&self) -> Result<Vec<TokenRecord>, StoreError> {
        Ok(self.read()?.tokens)
    }

    /// Creates a token with a unique name and returns its secret once.
    pub fn create(&self, name: &str, scope: Scope) -> Result<IssuedToken, StoreError> {
        self.create_with_limits(name, scope, None, None)
    }

    pub fn create_with_limits(
        &self,
        name: &str,
        scope: Scope,
        target: Option<StackTarget>,
        ttl_seconds: Option<u32>,
    ) -> Result<IssuedToken, StoreError> {
        let name = validate_name(name)?;
        let restricted = target.is_some() || ttl_seconds.is_some();
        if restricted && scope != Scope::Read {
            return Err(StoreError::Invalid(
                "MCP token limits require scope read".into(),
            ));
        }
        let _lock = self.lock()?;
        let mut file = self.read()?;
        if file.tokens.iter().any(|token| token.name == name) {
            return Err(StoreError::Invalid(format!(
                "an MCP token named {name:?} already exists; revoke it first"
            )));
        }
        let created_unix = (self.clock)();
        let expires_unix = ttl_seconds
            .map(|seconds| {
                created_unix
                    .checked_add(u64::from(seconds))
                    .filter(|&end| end > created_unix)
                    .ok_or_else(|| StoreError::Invalid("invalid MCP token lifetime".into()))
            })
            .transpose()?;
        let secret = new_secret()?;
        let record = TokenRecord {
            id: new_token_id()?,
            name,
            scope,
            created_unix,
            expires_unix,
            target,
            sha256: token_digest(&secret, restricted),
        };
        file.tokens.push(record.clone());
        self.write(&file)?;
        Ok(IssuedToken { record, secret })
    }

    /// Removes a token by id.
    pub fn revoke(&self, id: &str) -> Result<TokenRecord, StoreError> {
        if id.starts_with(SECRET_PREFIX) {
            return Err(StoreError::Invalid(
                "revoke requires the public MCP token ID".into(),
            ));
        }
        let _lock = self.lock()?;
        let mut file = self.read()?;
        let index = file
            .tokens
            .iter()
            .position(|token| token.id == id)
            .ok_or_else(|| StoreError::NotFound(id.to_string()))?;
        let removed = file.tokens.remove(index);
        self.write(&file)?;
        Ok(removed)
    }

    /// Check the credential and its lifetime. The HTTP layer must also resolve
    /// the pinned target against its live supervisor before granting access.
    pub fn authenticate(&self, secret: &str) -> Result<Option<TokenRecord>, StoreError> {
        if !secret.starts_with(SECRET_PREFIX) {
            return Ok(None);
        }
        let presented = digest(secret);
        let limited = token_digest(secret, true);
        let now = (self.clock)();
        Ok(self.read()?.tokens.into_iter().find(|token| {
            let expected = if token.restricted() {
                &limited
            } else {
                &presented
            };
            digests_equal(&token.sha256, expected) && token.valid_at(now)
        }))
    }

    /// Check again before releasing a potentially slow tool result.
    pub fn is_current(&self, record: &TokenRecord) -> Result<bool, StoreError> {
        Ok(record.valid_at((self.clock)()) && self.read()?.tokens.contains(record))
    }

    fn read(&self) -> Result<TokenFile, StoreError> {
        match fs::read(&self.path) {
            Ok(bytes) => serde_json::from_slice(&bytes)
                .map_err(|error| StoreError::Io(io::Error::new(io::ErrorKind::InvalidData, error))),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(TokenFile {
                version: FILE_VERSION,
                tokens: Vec::new(),
            }),
            Err(error) => Err(error.into()),
        }
    }

    /// Writes the file atomically (temp file + rename) with mode 0600.
    fn write(&self, file: &TokenFile) -> Result<(), StoreError> {
        let bytes = serde_json::to_vec_pretty(&TokenFile {
            version: FILE_VERSION,
            tokens: file.tokens.clone(),
        })
        .map_err(|error| StoreError::Io(io::Error::other(error)))?;
        let temp = self.path.with_extension("json.tmp");
        let mut handle = private_options().truncate(true).open(&temp)?;
        handle.write_all(&bytes)?;
        handle.sync_all()?;
        fs::rename(&temp, &self.path)?;
        Ok(())
    }

    /// Serialises writers through an exclusive lock next to the store.
    fn lock(&self) -> Result<File, StoreError> {
        self.ensure_dir()?;
        let lock = private_options().open(self.path.with_extension("lock"))?;
        lock.lock()?;
        Ok(lock)
    }

    fn ensure_dir(&self) -> io::Result<()> {
        let Some(dir) = self.path.parent() else {
            return Ok(());
        };
        fs::create_dir_all(dir)?;
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700))
    }
}

// Older servers ignore unknown JSON fields. A separate digest domain prevents
// them from silently accepting a restricted secret as a host-wide credential.
fn token_digest(secret: &str, restricted: bool) -> String {
    if restricted {
        digest(&format!("vzctl-mcp/limited/v1\0{secret}"))
    } else {
        digest(secret)
    }
}

fn private_options() -> OpenOptions {
    let mut options = OpenOptions::new();
    options.create(true).write(true).mode(0o600);
    options
}

fn validate_name(name: &str) -> Result<String, StoreError> {
    let name = name.trim();
    let valid = !name.is_empty()
        && name.chars().count() <= MAX_NAME_LEN
        && name
            .chars()
            .all(|c| c.is_alphanumeric() || matches!(c, ' ' | '-' | '_' | '.'));
    if valid {
        Ok(name.to_string())
    } else {
        Err(StoreError::Invalid(format!(
            "token name must be 1-{MAX_NAME_LEN} letters, digits, spaces, '-', '_' or '.'"
        )))
    }
}

fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or_default()
}

fn state_dir() -> PathBuf {
    if let Some(dir) = std::env::var_os("VZCTL_STATE_DIR").filter(|dir| !dir.is_empty()) {
        return PathBuf::from(dir);
    }
    let home = std::env::var_os("HOME").unwrap_or_default();
    PathBuf::from(home).join("Library/Application Support/vzctl")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_store(label: &str) -> TokenStore {
        let dir = std::env::temp_dir().join(format!(
            "vzctl-mcp-auth-{label}-{}-{}",
            std::process::id(),
            now_unix()
        ));
        let _ = fs::remove_dir_all(&dir);
        TokenStore::new(dir.join("mcp").join("tokens.json"))
    }

    #[test]
    fn create_authenticate_revoke_roundtrip() {
        let store = temp_store("roundtrip");
        let issued = store.create("claude-code", Scope::Control).unwrap();
        let error = store.revoke(&issued.secret).unwrap_err();
        assert!(!error.to_string().contains(&issued.secret));
        let found = store.authenticate(&issued.secret).unwrap().unwrap();
        assert_eq!(found.id, issued.record.id);
        assert_eq!(found.scope, Scope::Control);

        store.revoke(&issued.record.id).unwrap();
        assert!(store.authenticate(&issued.secret).unwrap().is_none());
    }

    #[test]
    fn file_never_contains_the_secret_and_is_private() {
        let store = temp_store("private");
        let issued = store.create("ci", Scope::Read).unwrap();
        let raw = fs::read_to_string(store.path()).unwrap();
        assert!(!raw.contains(&issued.secret));
        let mode = fs::metadata(store.path()).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }

    #[test]
    fn rejects_duplicate_and_invalid_names() {
        let store = temp_store("names");
        store.create("agent", Scope::Admin).unwrap();
        assert!(matches!(
            store.create("agent", Scope::Read),
            Err(StoreError::Invalid(_))
        ));
        assert!(matches!(
            store.create("bad/name", Scope::Read),
            Err(StoreError::Invalid(_))
        ));
    }

    #[test]
    fn unknown_secrets_and_ids_are_rejected() {
        let store = temp_store("unknown");
        assert!(store.authenticate("not-a-token").unwrap().is_none());
        assert!(matches!(
            store.revoke("t_missing"),
            Err(StoreError::NotFound(_))
        ));
    }

    #[test]
    fn lifetime_is_exclusive_and_never_grants_write_access() {
        let tokens = temp_store("lifetime").with_clock(|| 100);
        for scope in [Scope::Admin, Scope::Control] {
            assert!(tokens
                .create_with_limits("writer", scope, None, Some(1))
                .is_err());
        }
        assert!(tokens
            .create_with_limits("zero", Scope::Read, None, Some(0))
            .is_err());
        assert!(tokens
            .clone()
            .with_clock(|| u64::MAX)
            .create_with_limits("overflow", Scope::Read, None, Some(1))
            .is_err());
        let key = tokens
            .create_with_limits("reader", Scope::Read, None, Some(60))
            .unwrap();
        assert_eq!(key.record.expires_unix, Some(160));
        for (now, valid) in [
            (99, false),
            (100, true),
            (159, true),
            (160, false),
            (161, false),
        ] {
            let store = tokens.clone().with_clock(move || now);
            assert_eq!(store.authenticate(&key.secret).unwrap().is_some(), valid);
            assert_eq!(store.is_current(&key.record).unwrap(), valid);
        }
        assert_ne!(key.record.sha256, digest(&key.secret));
        tokens.revoke(&key.record.id).unwrap();
        assert!(!tokens.is_current(&key.record).unwrap());
    }

    #[test]
    fn legacy_file_survives_a_limited_creation_and_revocation() {
        let store = temp_store("legacy");
        store.ensure_dir().unwrap();
        let secret = "vzmcp_synthetic_fixture";
        let legacy = serde_json::json!({"version":1,"tokens":[{"id":"t_legacy",
            "name":"legacy", "scope":"control", "created_unix":1, "sha256":digest(secret)}]});
        fs::write(store.path(), legacy.to_string()).unwrap();
        let original = store.authenticate(secret).unwrap().unwrap();
        assert_eq!(original.scope, Scope::Control);
        assert!(!original.restricted());
        let key = store
            .create_with_limits("reader", Scope::Read, None, Some(60))
            .unwrap();
        assert_eq!(store.authenticate(secret).unwrap(), Some(original.clone()));
        store.revoke(&key.record.id).unwrap();
        assert_eq!(store.authenticate(secret).unwrap(), Some(original));
        let stored: serde_json::Value =
            serde_json::from_slice(&fs::read(store.path()).unwrap()).unwrap();
        assert_eq!(legacy, stored);
    }
}
