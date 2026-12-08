//! Explicit local source operations. The watcher only fetches or fast-forwards.
use super::checkout::{Checkout, Origin};
use super::git::{git, git_raw, LOCAL_TIMEOUT};
use crate::config::ConfigLock;
use serde::Serialize;
use std::collections::HashSet;
use std::ffi::OsStr;
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

pub(super) const LOCAL_REFS: &str = "refs/heads/";
const REMOTE_REFS: &str = "refs/remotes/";
const TEMPORARY_FILE: &str = "vzctl-temporary-source.json";

#[derive(Debug)]
pub(crate) struct WorktreeError {
    pub(crate) code: &'static str,
    pub(crate) message: String,
}

impl WorktreeError {
    pub(super) fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}

impl From<String> for WorktreeError {
    fn from(message: String) -> Self {
        let code = if message.contains("local changes to the following files would be overwritten")
        {
            "source_dirty"
        } else if message.contains("untracked working tree files would be overwritten") {
            "source_untracked"
        } else {
            "source_worktree"
        };
        Self::new(code, message)
    }
}

#[derive(Serialize)]
pub(crate) struct Branch {
    #[serde(rename = "ref")]
    pub(crate) full_ref: String,
    pub(crate) name: String,
}

pub(crate) fn branches(checkout: &Checkout) -> Result<Vec<Branch>, WorktreeError> {
    let worktree = Worktree::open(checkout)?;
    let listing = worktree.git(&[
        "for-each-ref",
        "--format=%(refname)%09%(symref)",
        LOCAL_REFS,
        REMOTE_REFS,
    ])?;
    Ok(listing
        .lines()
        .filter_map(|line| {
            let (full_ref, symbolic_target) = line.split_once('\t').unwrap_or((line, ""));
            let name = branch_name(full_ref)?;
            symbolic_target.is_empty().then(|| Branch {
                full_ref: full_ref.to_owned(),
                name: name.to_owned(),
            })
        })
        .collect())
}

pub(super) fn branch_name(full_ref: &str) -> Option<&str> {
    full_ref
        .strip_prefix(LOCAL_REFS)
        .or_else(|| full_ref.strip_prefix(REMOTE_REFS))
}

/// Restore tracked files and the index to HEAD, protecting the active stack config.
pub(crate) fn reset(checkout: &Checkout, config: &Path) -> Result<(), WorktreeError> {
    let worktree = Worktree::open(checkout)?;
    let _lock = worktree.lock()?;
    worktree.ensure_idle()?;
    let protected = worktree.protected_paths(config)?;
    let excludes: Vec<String> = protected
        .iter()
        .map(|path| format!(":(exclude,literal){path}"))
        .collect();
    let paths: Vec<_> = std::iter::once(".")
        .chain(excludes.iter().map(String::as_str))
        .collect();
    worktree.protect_untracked(&paths)?;
    let mut args = vec![
        "restore",
        "--source=HEAD",
        "--staged",
        "--worktree",
        "--no-recurse-submodules",
        "--",
    ];
    args.extend(paths);
    worktree.mutate(&args)
}

/// Take the same locks as reset/switch before an update can fetch or apply any
/// source. Sort and deduplicate checkout aliases across stacks.
pub(super) fn lock_updates(checkouts: &[Checkout]) -> Result<Vec<ConfigLock>, WorktreeError> {
    let mut paths: Vec<_> = checkouts
        .iter()
        .filter_map(|checkout| Worktree::open(checkout).ok())
        .map(|worktree| worktree.metadata)
        .collect();
    paths.sort();
    paths.dedup();
    paths
        .iter()
        .map(|path| ConfigLock::acquire(path).map_err(busy))
        .collect()
}

fn busy(message: String) -> WorktreeError {
    WorktreeError::new("source_busy", message)
}

pub(super) struct Worktree {
    pub(super) dir: PathBuf,
    pub(super) metadata: PathBuf,
}

impl Worktree {
    pub(super) fn open(checkout: &Checkout) -> Result<Self, WorktreeError> {
        if checkout.origin != Origin::Local {
            return Err(WorktreeError::new(
                "source_worktree",
                "source is not a local checkout",
            ));
        }
        let dir = resolved_path(&checkout.dir, true)
            .map_err(|error| format!("cannot locate Git worktree: {error}"))?;
        let root = git_path(&dir, "--show-toplevel")?;
        if resolved_path(&root, true).ok().as_ref() != Some(&dir) {
            return Err(WorktreeError::new(
                "source_worktree",
                "source path must be the root of its Git worktree",
            ));
        }
        Ok(Self {
            metadata: metadata_path(&dir)?,
            dir,
        })
    }

    pub(super) fn lock(&self) -> Result<ConfigLock, WorktreeError> {
        ConfigLock::acquire(&self.metadata).map_err(busy)
    }

    pub(super) fn git(&self, args: &[&str]) -> Result<String, WorktreeError> {
        Ok(git(&self.dir, args, LOCAL_TIMEOUT)?)
    }

    pub(super) fn mutate(&self, args: &[&str]) -> Result<(), WorktreeError> {
        let mut command = vec!["-c", "core.hooksPath=/dev/null"];
        command.extend(args);
        self.git(&command).map(|_| ())
    }

    pub(super) fn ensure_clean(&self) -> Result<(), WorktreeError> {
        self.ensure_idle()?;
        let changes = self.git(&["status", "--porcelain", "--untracked-files=no"])?;
        if !changes.is_empty() {
            return Err(WorktreeError::new(
                "source_dirty",
                "commit or reset local changes before switching branches",
            ));
        }
        Ok(())
    }

    fn ensure_idle(&self) -> Result<(), WorktreeError> {
        const OPERATIONS: &[&str] = &[
            "MERGE_HEAD",
            "CHERRY_PICK_HEAD",
            "REVERT_HEAD",
            "rebase-apply",
            "rebase-merge",
            "sequencer",
        ];
        if OPERATIONS
            .iter()
            .any(|operation| self.metadata.with_file_name(operation).exists())
        {
            return Err(busy(
                "finish or abort the Git operation in progress".to_string(),
            ));
        }
        Ok(())
    }

    /// Protect the config file and any in-worktree symlinks needed to reach it.
    fn protected_paths(&self, config: &Path) -> Result<Vec<String>, WorktreeError> {
        let config_paths = config_path_chain(config)
            .map_err(|error| format!("cannot locate stack config: {error}"))?;
        let mut paths: Vec<_> = config_paths
            .iter()
            .filter_map(|path| path.strip_prefix(&self.dir).ok())
            .map(|path| {
                path.to_str()
                    .map(str::to_owned)
                    .ok_or("stack config path is not UTF-8")
            })
            .collect::<Result<_, _>>()
            .map_err(str::to_owned)?;
        paths.sort();
        paths.dedup();
        Ok(paths)
    }

    pub(super) fn protect_config(&self, config: &Path, target: &str) -> Result<(), WorktreeError> {
        for path in self.protected_paths(config)? {
            let path = format!(":(literal){path}");
            let entries = |tree| {
                git_raw(
                    &self.dir,
                    &["ls-tree", "-z", "--full-tree", tree, "--", &path],
                    LOCAL_TIMEOUT,
                )
            };
            if entries("HEAD")? != entries(target)? {
                return Err(WorktreeError::new(
                    "source_config_changed",
                    "the target branch would change the active stack config",
                ));
            }
        }
        Ok(())
    }

    /// Git restore overwrites untracked paths if they obstruct a tracked path.
    fn protect_untracked(&self, paths: &[&str]) -> Result<(), WorktreeError> {
        let mut diff = vec![
            "diff",
            "--name-only",
            "--no-renames",
            "--no-ext-diff",
            "-z",
            "HEAD",
            "--",
        ];
        diff.extend(paths);
        let changed = git_raw(&self.dir, &diff, LOCAL_TIMEOUT)?;
        if changed.is_empty() {
            return Ok(());
        }
        // Include ignored paths as well, collapsing entirely untracked directories.
        let untracked = git_raw(
            &self.dir,
            &[
                "ls-files",
                "--others",
                "--directory",
                "--no-empty-directory",
                "-z",
            ],
            LOCAL_TIMEOUT,
        )?;
        let changed = git_paths(&changed);
        let untracked = git_paths(&untracked);
        if includes_ancestor(&changed, &untracked)
            || includes_ancestor(&untracked, &changed)
            || (matches!(
                self.git(&["config", "--bool", "--get", "core.ignorecase"])
                    .as_deref(),
                Ok("true")
            ) && (self.includes_same_file(&changed, &untracked)
                || self.includes_same_file(&untracked, &changed)))
        {
            return Err(WorktreeError::new(
                "source_untracked",
                "untracked files obstruct restoring tracked files",
            ));
        }
        Ok(())
    }

    /// File names on the default macOS volume may differ from Git's spelling.
    fn includes_same_file(&self, paths: &HashSet<&Path>, candidates: &HashSet<&Path>) -> bool {
        let identity = |path: &Path| {
            let metadata = self.dir.join(path).symlink_metadata().ok()?;
            Some((metadata.dev(), metadata.ino()))
        };
        let candidates: HashSet<_> = candidates
            .iter()
            .filter_map(|path| identity(path))
            .collect();
        paths
            .iter()
            .flat_map(|path| path.ancestors())
            .filter_map(identity)
            .any(|entry| candidates.contains(&entry))
    }
}

/// Follow the first symlink in the path at each step so indirect links and
/// links introduced by a parent directory are protected along with the file.
fn config_path_chain(path: &Path) -> std::io::Result<Vec<PathBuf>> {
    let mut candidate = path.to_owned();
    let mut chain = Vec::new();
    for _ in 0..64 {
        let Some(symlink) = candidate
            .ancestors()
            .filter(|path| path.is_symlink())
            .last()
        else {
            chain.push(resolved_path(&candidate, true)?);
            return Ok(chain);
        };
        let remainder = candidate
            .strip_prefix(symlink)
            .expect("symlink is an ancestor");
        let alias = resolved_path(symlink, false)?;
        let mut target = alias.with_file_name(fs::read_link(&alias)?);
        if !remainder.as_os_str().is_empty() {
            target.push(remainder);
        }
        chain.push(alias);
        candidate = target;
    }
    Err(std::io::Error::new(
        std::io::ErrorKind::InvalidInput,
        "too many symbolic links",
    ))
}

/// On macOS, resolving an open descriptor recovers the actual path spelling
/// even when a case-insensitive lookup used a different spelling.
#[cfg(target_os = "macos")]
fn resolved_path(path: &Path, follow_symlink: bool) -> std::io::Result<PathBuf> {
    use std::fs::OpenOptions;
    use std::os::{fd::AsRawFd, unix::fs::OpenOptionsExt};

    let flags = if follow_symlink { 0 } else { libc::O_SYMLINK };
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(flags)
        .open(path)?;
    let mut buffer = [0; libc::PATH_MAX as usize];
    // SAFETY: The open descriptor stays live and F_GETPATH writes at most PATH_MAX bytes.
    if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETPATH, buffer.as_mut_ptr()) } < 0 {
        return Err(std::io::Error::last_os_error());
    }
    let end = buffer
        .iter()
        .position(|byte| *byte == 0)
        .unwrap_or(buffer.len());
    Ok(PathBuf::from(OsStr::from_bytes(&buffer[..end])))
}

#[cfg(not(target_os = "macos"))]
fn resolved_path(path: &Path, follow_symlink: bool) -> std::io::Result<PathBuf> {
    if follow_symlink {
        return path.canonicalize();
    }
    let parent = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let name = path.file_name().ok_or(std::io::ErrorKind::InvalidInput)?;
    Ok(parent.canonicalize()?.join(name))
}

pub(super) fn metadata_path(dir: &Path) -> Result<PathBuf, String> {
    Ok(git_path(dir, "--absolute-git-dir")?.join(TEMPORARY_FILE))
}

fn git_path(dir: &Path, flag: &str) -> Result<PathBuf, String> {
    let raw = git_raw(dir, &["rev-parse", flag], LOCAL_TIMEOUT)?;
    let path = raw.strip_suffix(b"\n").unwrap_or(&raw);
    Ok(PathBuf::from(OsStr::from_bytes(path)))
}

fn git_paths(output: &[u8]) -> HashSet<&Path> {
    output
        .split(|byte| *byte == 0)
        .filter(|path| !path.is_empty())
        .map(|path| Path::new(OsStr::from_bytes(path)))
        .collect()
}

fn includes_ancestor(paths: &HashSet<&Path>, candidates: &HashSet<&Path>) -> bool {
    paths.iter().any(|path| {
        path.ancestors()
            .any(|ancestor| candidates.contains(ancestor))
    })
}
