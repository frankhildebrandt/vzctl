//! Resolve a source without fetching, switching branches or refreshing its index.
use super::checkout::{Checkout, Origin};
use super::git::{self, LOCAL_TIMEOUT, NETWORK_TIMEOUT};
use std::path::Path;
use std::process::Command;

/// A CI hook can export the invoking repository's index and worktree. Only
/// inspect the declared checkout, and never fetch missing partial-clone objects.
fn command() -> Command {
    let mut command = Command::new("git");
    command
        .env_remove("GIT_DIR")
        .env_remove("GIT_COMMON_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_INDEX_FILE")
        .env_remove("GIT_OBJECT_DIRECTORY")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_NO_REPLACE_OBJECTS", "1")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .args([
            "-c",
            "core.fsmonitor=false",
            "-c",
            "core.hooksPath=/dev/null",
        ]);
    command
}

fn local(dir: &Path, args: &[&str]) -> Result<Vec<u8>, String> {
    let mut command = command();
    command.arg("-C").arg(dir).args(args);
    git::run(command, LOCAL_TIMEOUT)
}

/// Never put Git diagnostics (which can include a remote URL) in the lock report.
pub(crate) fn locked_commit(checkout: &Checkout, lock: &Path) -> Result<String, &'static str> {
    let remote = match &checkout.origin {
        Origin::Local => None,
        Origin::Managed { url } => {
            let branch = checkout.branch.as_deref().ok_or("missing branch")?;
            let reference = format!("refs/heads/{branch}");
            let mut query = command();
            query.args(["ls-remote", "--refs", "--exit-code", "--", url, &reference]);
            let output = git::run(query, NETWORK_TIMEOUT)
                .and_then(git::text)
                .map_err(|_| "cannot resolve remote branch (check access and branch name)")?;
            let commit = output
                .strip_suffix(&format!("\t{reference}"))
                .filter(|id| full_id(id))
                .ok_or("expected exactly one full remote commit ID")?
                .to_owned();
            if !checkout
                .dir
                .try_exists()
                .map_err(|_| "cannot inspect managed clone")?
            {
                return Ok(commit);
            }
            Some(commit)
        }
    };

    let dir = &checkout.dir;
    let query = |args: &[&str]| local(dir, args).and_then(git::text);
    let root = query(&["rev-parse", "--show-toplevel"]).map_err(|_| "missing Git checkout")?;
    let root = Path::new(&root)
        .canonicalize()
        .map_err(|_| "cannot locate checkout")?;
    if dir.canonicalize().as_ref().ok() != Some(&root) {
        return Err("source must point to the Git worktree root");
    }
    if let Some(branch) = &checkout.branch {
        let current = query(&["symbolic-ref", "--quiet", "HEAD"]);
        if current.as_deref().ok() != Some(&format!("refs/heads/{branch}")) {
            return Err("checkout is not on the configured branch");
        }
    }
    let mut commit = query(&["rev-parse", "--verify", "HEAD^{commit}"])
        .map_err(|_| "cannot resolve HEAD to a commit")?;
    if !full_id(&commit) {
        return Err("expected a full Git commit ID");
    }
    if remote.is_some_and(|id| id != commit) {
        return Err("managed checkout and remote branch have different commits");
    }

    // The lock itself can be tracked in this source. Exclude only that one
    // literal path, including when the config lives below the worktree root.
    let relative = lock.strip_prefix(&root).ok();
    let mut status = vec!["status", "--porcelain", "--untracked-files=no", "--", "."];
    let exclude;
    if let Some(path) = relative {
        exclude = format!(
            ":(top,exclude,literal){}",
            path.to_str().ok_or("non-UTF-8 lock path")?
        );
        status.push(&exclude);
    }
    if !local(dir, &status)
        .map_err(|_| "cannot check Git status")?
        .is_empty()
    {
        return Err("tracked files have local changes");
    }
    // A commit cannot contain its own ID. Peel single-parent commits whose
    // entire change is the lockfile. Empty commits and merges still count.
    if let Some(path) = relative {
        loop {
            let changed = local(
                dir,
                &[
                    "diff-tree",
                    "-r",
                    "--no-commit-id",
                    "--name-only",
                    "--no-renames",
                    "-z",
                    &commit,
                ],
            )
            .map_err(|_| "cannot check lock-only commit")?;
            if changed.strip_suffix(&[0]) != Some(path.as_os_str().as_encoded_bytes()) {
                break;
            }
            commit = query(&["rev-parse", "--verify", &format!("{commit}^")])
                .map_err(|_| "cannot determine parent of lock-only commit")?;
        }
    }
    Ok(commit)
}

fn full_id(id: &str) -> bool {
    matches!(id.len(), 40 | 64) && id.bytes().all(|b| b.is_ascii_hexdigit())
}
