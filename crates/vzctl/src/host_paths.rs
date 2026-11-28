//! Trust boundary for host paths referenced by stack configs (`spec.volumes`).
//!
//! A `hypernetwork.config.yaml` may come from any Git repository, so the
//! paths it shares into guests via virtiofs are checked against a host-side
//! policy:
//!
//! 1. Symlinks are resolved first (`canonicalize`), so links inside the stack
//!    directory cannot escape it.
//! 2. Sensitive host locations are always denied — the path itself, anything
//!    below it, and every ancestor of it (so `/`, `/Users` and `$HOME` are
//!    rejected because they contain `~/.ssh`).
//! 3. Paths inside the (canonical) stack directory are allowed.
//! 4. Anything else must sit below a root listed in the host allowlist
//!    `$VZCTL_STATE_DIR/config/volume-allowlist` (one absolute path per line,
//!    `#` comments, `~/` expands to `$HOME`). The allowlist lives under
//!    Application Support, never in the stack repository.

use std::env;
use std::fs;
use std::path::{Path, PathBuf};

pub(crate) const VOLUME_ALLOWLIST_FILE: &str = "volume-allowlist";

#[derive(Clone, Debug)]
pub(crate) struct HostPathPolicy {
    home: Option<PathBuf>,
    state_dir: PathBuf,
    allowlist: Vec<PathBuf>,
}

impl HostPathPolicy {
    /// Policy for the current user (`$HOME`, `$VZCTL_STATE_DIR` or the default
    /// Application Support directory) including the on-disk allowlist.
    pub(crate) fn from_env() -> Self {
        let home = env::var_os("HOME")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from);
        let state_dir = env::var_os("VZCTL_STATE_DIR")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                home.clone()
                    .unwrap_or_default()
                    .join("Library")
                    .join("Application Support")
                    .join("vzctl")
            });
        let allowlist = load_allowlist(&allowlist_path(&state_dir), home.as_deref());
        Self {
            home,
            state_dir,
            allowlist,
        }
    }

    #[cfg(test)]
    pub(crate) fn new(home: Option<PathBuf>, state_dir: PathBuf, allowlist: Vec<PathBuf>) -> Self {
        let allowlist = allowlist
            .into_iter()
            .map(|path| canonical_or_self(&path))
            .collect();
        Self {
            home,
            state_dir,
            allowlist,
        }
    }

    pub(crate) fn allowlist_path(&self) -> PathBuf {
        allowlist_path(&self.state_dir)
    }

    /// Sensitive subtrees (canonicalized where they exist).
    fn sensitive_roots(&self) -> Vec<PathBuf> {
        let mut roots: Vec<PathBuf> = [
            "/etc",
            "/private/etc",
            "/private/var/db",
            "/private/var/root",
            "/private/var/run",
            "/var/db",
            "/var/root",
            "/System",
            "/Library",
            "/bin",
            "/sbin",
            "/usr",
            "/dev",
            "/cores",
            "/Applications",
        ]
        .iter()
        .map(PathBuf::from)
        .collect();
        if let Some(home) = &self.home {
            for relative in [
                ".ssh",
                ".gnupg",
                ".aws",
                ".kube",
                ".docker",
                ".azure",
                ".config/gcloud",
                ".config/gh",
                ".netrc",
                ".password-store",
                "Library",
            ] {
                roots.push(home.join(relative));
            }
        }
        roots.push(self.state_dir.clone());
        let mut out = Vec::with_capacity(roots.len() * 2);
        for root in roots {
            let canonical = canonical_or_self(&root);
            if canonical != root {
                out.push(canonical);
            }
            out.push(root);
        }
        out
    }

    /// Check a volume source. Returns the canonical (symlink-free) path on
    /// success. `stack_dir` is the directory holding `hypernetwork.config.yaml`.
    pub(crate) fn check_volume(
        &self,
        raw: &str,
        stack_dir: Option<&Path>,
    ) -> Result<PathBuf, String> {
        let candidate = PathBuf::from(raw);
        let joined = if candidate.is_absolute() {
            candidate
        } else {
            match stack_dir {
                Some(dir) if dir.as_os_str().is_empty() => Path::new(".").join(candidate),
                Some(dir) => dir.join(candidate),
                None => {
                    return Err(format!(
                        "relative volume path {raw:?} needs a stack directory"
                    ))
                }
            }
        };
        let canonical = fs::canonicalize(&joined).map_err(|error| {
            format!(
                "volume path {:?} is not an existing directory: {error}",
                joined.display()
            )
        })?;
        if !canonical.is_dir() {
            return Err(format!(
                "volume path {:?} is not an existing directory",
                canonical.display()
            ));
        }
        if let Some(root) = self
            .sensitive_roots()
            .iter()
            .find(|root| canonical.starts_with(root) || root.starts_with(&canonical))
        {
            return Err(format!(
                "volume path {:?} resolves to {:?}, which is or contains the protected host location {:?}; sensitive paths are never shared into guests",
                raw,
                canonical.display(),
                root.display()
            ));
        }
        if let Some(dir) = stack_dir {
            let dir = if dir.as_os_str().is_empty() {
                Path::new(".")
            } else {
                dir
            };
            if let Ok(stack_root) = fs::canonicalize(dir) {
                if canonical.starts_with(&stack_root) {
                    return Ok(canonical);
                }
            }
        }
        if self
            .allowlist
            .iter()
            .any(|root| canonical.starts_with(root))
        {
            return Ok(canonical);
        }
        Err(format!(
            "volume path {:?} resolves to {:?}, outside the stack directory; add the directory (or a parent) to the host allowlist {} to share it",
            raw,
            canonical.display(),
            self.allowlist_path().display()
        ))
    }
}

fn allowlist_path(state_dir: &Path) -> PathBuf {
    state_dir.join("config").join(VOLUME_ALLOWLIST_FILE)
}

fn canonical_or_self(path: &Path) -> PathBuf {
    fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

fn load_allowlist(path: &Path, home: Option<&Path>) -> Vec<PathBuf> {
    let Ok(contents) = fs::read_to_string(path) else {
        return Vec::new();
    };
    parse_allowlist(&contents, home)
}

pub(crate) fn parse_allowlist(contents: &str, home: Option<&Path>) -> Vec<PathBuf> {
    contents
        .lines()
        .map(|line| line.split('#').next().unwrap_or("").trim())
        .filter(|line| !line.is_empty())
        .filter_map(|line| {
            let path = match (line.strip_prefix("~/"), home) {
                (Some(rest), Some(home)) => home.join(rest),
                (Some(_), None) => return None,
                (None, _) => PathBuf::from(line),
            };
            // Only absolute, existing roots count; canonicalize so the
            // prefix check works against canonical candidates.
            if !path.is_absolute() {
                return None;
            }
            fs::canonicalize(&path).ok()
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    fn temp_root(name: &str) -> PathBuf {
        let root = env::temp_dir().join(format!(
            "vzctl-host-paths-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&root).unwrap();
        fs::canonicalize(root).unwrap()
    }

    fn policy(home: &Path, allow: Vec<PathBuf>) -> HostPathPolicy {
        HostPathPolicy::new(
            Some(home.to_path_buf()),
            home.join("Library/Application Support/vzctl"),
            allow,
        )
    }

    #[test]
    fn allows_paths_inside_stack_dir() {
        let root = temp_root("inside");
        let home = root.join("home");
        let stack = home.join("work/stack");
        fs::create_dir_all(stack.join("share")).unwrap();
        let policy = policy(&home, Vec::new());
        let resolved = policy.check_volume("./share", Some(&stack)).unwrap();
        assert_eq!(resolved, stack.join("share"));
        assert!(policy.check_volume(".", Some(&stack)).is_ok());
    }

    #[test]
    fn rejects_paths_outside_stack_without_allowlist() {
        let root = temp_root("outside");
        let home = root.join("home");
        let stack = home.join("work/stack");
        let other = home.join("work/other");
        fs::create_dir_all(&stack).unwrap();
        fs::create_dir_all(&other).unwrap();
        let policy = policy(&home, Vec::new());
        let error = policy.check_volume("../other", Some(&stack)).unwrap_err();
        assert!(error.contains("volume-allowlist"), "{error}");
        let error = policy
            .check_volume(other.to_str().unwrap(), Some(&stack))
            .unwrap_err();
        assert!(error.contains("outside the stack directory"), "{error}");

        let allowed = super::HostPathPolicy::new(
            Some(home.clone()),
            home.join("Library/Application Support/vzctl"),
            vec![home.join("work")],
        );
        assert_eq!(
            allowed.check_volume("../other", Some(&stack)).unwrap(),
            other
        );
    }

    #[test]
    fn rejects_symlink_escape_from_stack_dir() {
        let root = temp_root("symlink");
        let home = root.join("home");
        let stack = home.join("work/stack");
        fs::create_dir_all(&stack).unwrap();
        fs::create_dir_all(home.join(".ssh")).unwrap();
        fs::create_dir_all(home.join("elsewhere")).unwrap();
        symlink(home.join(".ssh"), stack.join("keys")).unwrap();
        symlink(home.join("elsewhere"), stack.join("out")).unwrap();
        let policy = policy(&home, vec![home.clone()]);
        let error = policy.check_volume("keys", Some(&stack)).unwrap_err();
        assert!(error.contains("protected host location"), "{error}");
        let policy = super::HostPathPolicy::new(
            Some(home.clone()),
            home.join("Library/Application Support/vzctl"),
            Vec::new(),
        );
        let error = policy.check_volume("out", Some(&stack)).unwrap_err();
        assert!(error.contains("outside the stack directory"), "{error}");
    }

    #[test]
    fn sensitive_paths_denied_even_when_allowlisted() {
        let root = temp_root("sensitive");
        let home = root.join("home");
        for dir in [".ssh", ".aws", ".kube", ".gnupg", "Library/Keychains"] {
            fs::create_dir_all(home.join(dir)).unwrap();
        }
        fs::create_dir_all(home.join("Library/Application Support/vzctl")).unwrap();
        let policy = policy(&home, vec![PathBuf::from("/"), home.clone()]);
        for raw in [
            "/".to_string(),
            "/etc".to_string(),
            "/System".to_string(),
            home.display().to_string(),
            home.join(".ssh").display().to_string(),
            home.join(".aws").display().to_string(),
            home.join(".kube").display().to_string(),
            home.join(".gnupg").display().to_string(),
            home.join("Library/Keychains").display().to_string(),
            home.join("Library/Application Support/vzctl")
                .display()
                .to_string(),
        ] {
            let error = policy.check_volume(&raw, None).unwrap_err();
            assert!(error.contains("protected host location"), "{raw}: {error}");
        }
        // A stack that lives in $HOME cannot share $HOME itself via ".".
        let error = policy.check_volume(".", Some(&home)).unwrap_err();
        assert!(error.contains("protected host location"), "{error}");
    }

    #[test]
    fn parses_allowlist_lines() {
        let root = temp_root("allowlist");
        let home = root.join("home");
        fs::create_dir_all(home.join("src")).unwrap();
        fs::create_dir_all(root.join("data")).unwrap();
        let contents = format!(
            "# comment\n\n~/src\n{} # trailing comment\nrelative/ignored\n/does/not/exist\n",
            root.join("data").display()
        );
        let parsed = parse_allowlist(&contents, Some(&home));
        assert_eq!(parsed, vec![home.join("src"), root.join("data")]);
    }

    #[test]
    fn missing_paths_are_reported() {
        let root = temp_root("missing");
        let policy = policy(&root, Vec::new());
        let error = policy.check_volume("nope", Some(&root)).unwrap_err();
        assert!(error.contains("not an existing directory"), "{error}");
    }
}
