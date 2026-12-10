use std::path::{Path, PathBuf};
use std::process::Command;

/// Record the checkout that produced this CLI, including linked worktrees.
pub(super) fn emit(source_root: &Path) {
    println!(
        "cargo:rustc-env=VZCTL_BUILD_SOURCE_ROOT={}",
        source_root.display()
    );
    let git = |args: &[&str]| {
        let output = Command::new("git")
            .current_dir(source_root)
            .args(args)
            .output()
            .ok()?;
        output.status.success().then(|| {
            String::from_utf8_lossy(&output.stdout)
                .trim_end()
                .to_owned()
        })
    };
    if !source_root.join(".git").exists() {
        println!("cargo:rustc-env=VZCTL_BUILD_COMMIT=unknown");
        return;
    }
    let commit = git(&["rev-parse", "--verify", "HEAD"]).unwrap_or_else(|| "unknown".into());
    println!("cargo:rustc-env=VZCTL_BUILD_COMMIT={commit}");
    let git_path = |name: &str| {
        git(&["rev-parse", "--path-format=absolute", "--git-path", name]).map(PathBuf::from)
    };
    let watch = |path: &Path| println!("cargo:rerun-if-changed={}", path.display());
    if let Some(head) = git_path("HEAD") {
        watch(&head);
    }
    if let Some(branch) = git(&["symbolic-ref", "-q", "HEAD"]).and_then(|name| git_path(&name)) {
        // A commit on a packed branch creates a new loose ref in this directory.
        if let Some(existing) = branch.ancestors().find(|path| path.exists()) {
            watch(existing);
        }
        if let Some(packed) = git_path("packed-refs").filter(|path| path.is_file()) {
            watch(&packed);
        }
    }
}
