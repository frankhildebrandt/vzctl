//! Serves the bundled vzctl skills through the MCP skills extension (SEP-2640).

use rmcp::handler::server::skill_catalog::SkillCatalog;
use std::path::PathBuf;

use crate::api::vzctl_state_dir;

/// Directory the bundled skills are materialised into for the catalog.
fn skills_dir() -> PathBuf {
    vzctl_state_dir().join("mcp").join("skills")
}

/// Writes the bundled skills to disk and opens them as a catalog.
///
/// Skills are optional: on failure the server keeps running without them and
/// logs the reason to stderr (stdout belongs to the stdio transport).
pub(crate) fn load_catalog() -> Option<SkillCatalog> {
    let dir = skills_dir();
    let result = vzctl_skills::write_all(&dir)
        .map_err(|error| error.to_string())
        .and_then(|_| SkillCatalog::from_dir(&dir).map_err(|error| error.to_string()));
    match result {
        Ok(catalog) => Some(catalog),
        Err(error) => {
            eprintln!("vzctl-mcp: skills unavailable ({}): {error}", dir.display());
            None
        }
    }
}
