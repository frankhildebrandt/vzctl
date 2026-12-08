//! Which project `vzctl docker` talks to when `--project` is missing.
use super::default_vm;
use serde_yaml::Value;
use std::fs;
use std::path::Path;

/// `--project` wins, then the stack in `dir` (its `spec.project`), then the
/// default Docker VM's project.
pub(super) fn resolve(explicit: Option<String>, dir: &Path) -> String {
    explicit
        .or_else(|| stack_project(dir))
        .unwrap_or_else(|| default_vm::PROJECT.to_string())
}

/// `spec.project` of `dir/hypernetwork.config.yaml`, if the file exists and
/// names one. The file is only read, not validated.
fn stack_project(dir: &Path) -> Option<String> {
    let source = fs::read_to_string(crate::config::config_path(dir)).ok()?;
    let document: Value = serde_yaml::from_str(&source).ok()?;
    let project = document.get("spec")?.get("project")?.as_str()?.trim();
    (!project.is_empty()).then(|| project.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT: AtomicU64 = AtomicU64::new(0);

    /// A fresh folder, with `config` as its stack file when given.
    fn stack_dir(config: Option<&str>) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "vzctl-docker-project-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir_all(&dir).unwrap();
        if let Some(config) = config {
            fs::write(dir.join("hypernetwork.config.yaml"), config).unwrap();
        }
        dir
    }

    #[test]
    fn explicit_project_wins_over_the_stack() {
        let dir = stack_dir(Some("spec:\n  project: lab\n"));
        assert_eq!(resolve(Some("other".into()), &dir), "other");
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn stack_folder_names_the_project() {
        let dir = stack_dir(Some("apiVersion: hypernetwork/v1\nspec:\n  project: lab\n"));
        assert_eq!(resolve(None, &dir), "lab");
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn anything_else_falls_back_to_the_default_vm() {
        for config in [
            None,
            Some("spec: {}\n"),
            Some(": not yaml"),
            Some("spec:\n  project: ' '\n"),
        ] {
            let dir = stack_dir(config);
            assert_eq!(resolve(None, &dir), default_vm::PROJECT);
            fs::remove_dir_all(dir).unwrap();
        }
    }
}
