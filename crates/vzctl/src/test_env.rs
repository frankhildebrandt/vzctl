//! One process-wide lock for unit tests that mutate environment variables
//! (#87 F55). `std::env::set_var` races with concurrent `getenv` in other test
//! threads (UB on macOS libc), and per-module locks do not exclude each other
//! when two modules touch the same variable (e.g. `VZCTL_IWATCH_*` in
//! `iwatch_bin` and `guest_utils`). Every test that calls `set_var` or
//! `remove_var` must hold [`lock`] for the whole mutate → use → restore span.

use std::sync::{Mutex, MutexGuard};

static ENV_LOCK: Mutex<()> = Mutex::new(());

/// Acquire the global env lock; a test that panicked while holding it does not
/// poison the remaining tests.
pub(crate) fn lock() -> MutexGuard<'static, ()> {
    ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::path::Path;

    fn rust_files(dir: &Path, out: &mut Vec<std::path::PathBuf>) {
        for entry in fs::read_dir(dir).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                rust_files(&path, out);
            } else if path.extension().is_some_and(|ext| ext == "rs") {
                out.push(path);
            }
        }
    }

    /// Guard against new per-module env locks or unlocked env mutation.
    #[test]
    fn every_env_mutating_module_uses_the_global_lock() {
        let mut files = Vec::new();
        rust_files(
            &Path::new(env!("CARGO_MANIFEST_DIR")).join("src"),
            &mut files,
        );
        let mut offenders = Vec::new();
        for file in files {
            if file.ends_with("test_env.rs") {
                continue;
            }
            let source = fs::read_to_string(&file).unwrap();
            let mutates = source.contains("env::set_var(") || source.contains("env::remove_var(");
            if mutates && !source.contains("test_env::lock()") {
                offenders.push(file.display().to_string());
            }
        }
        assert!(
            offenders.is_empty(),
            "env mutation without crate::test_env::lock(): {offenders:?}"
        );
    }
}
