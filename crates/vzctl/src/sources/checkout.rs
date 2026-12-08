//! Where a source lives on disk: a user-owned local checkout (`path`) or a
//! vzctl-managed clone (`url`) under the project state directory.
use crate::config::SourceConfig;
use std::path::{Path, PathBuf};

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct Checkout {
    pub(crate) name: String,
    pub(crate) dir: PathBuf,
    pub(crate) origin: Origin,
    /// Configured branch; `None` follows the checked-out branch (`auto`).
    pub(crate) branch: Option<String>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) enum Origin {
    /// The user's working copy: never switched or cloned by vzctl.
    Local,
    /// Clone owned by vzctl; may be created and switched to the configured branch.
    Managed { url: String },
}

impl Origin {
    pub(crate) fn kind(&self) -> &'static str {
        match self {
            Origin::Local => "path",
            Origin::Managed { .. } => "url",
        }
    }
}

/// Resolves a declared source against the config directory and state dir.
pub(crate) fn locate(
    name: &str,
    source: &SourceConfig,
    config_dir: &Path,
    state_dir: &Path,
    project: &str,
) -> Checkout {
    let (dir, origin) = match &source.url {
        Some(url) => (
            managed_dir(state_dir, project, name),
            Origin::Managed { url: url.clone() },
        ),
        None => (
            local_dir(config_dir, source.path.as_deref().unwrap_or(".")),
            Origin::Local,
        ),
    };
    Checkout {
        name: name.to_string(),
        dir,
        origin,
        branch: source.fixed_branch().map(str::to_string),
    }
}

/// `path` relative to the config, canonical when it exists (`lab/.` → `lab`).
fn local_dir(config_dir: &Path, path: &str) -> PathBuf {
    let dir = config_dir.join(path);
    std::fs::canonicalize(&dir).unwrap_or(dir)
}

pub(crate) fn managed_dir(state_dir: &Path, project: &str, name: &str) -> PathBuf {
    state_dir
        .join("projects")
        .join(project)
        .join("sources")
        .join(name)
}
