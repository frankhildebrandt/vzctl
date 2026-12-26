//! Serves the bundled vzctl skills through the MCP skills extension (SEP-2640).

use rmcp::handler::server::skill_catalog::SkillCatalog;

/// rmcp snapshots every file in the catalog tree. Use a private, fresh tree
/// so parallel servers and files left by older versions cannot mix bundles.
/// The snapshot owns its bytes after the temporary directory is dropped.
fn bundled_catalog() -> Result<SkillCatalog, Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    vzctl_skills::write_all(dir.path())?;
    Ok(SkillCatalog::from_dir(dir.path())?)
}

/// Opens the skills bundled with this binary.
///
/// Skills are optional: on failure the server keeps running without them and
/// logs the reason to stderr (stdout belongs to the stdio transport).
pub(crate) fn load_catalog() -> Option<SkillCatalog> {
    match bundled_catalog() {
        Ok(catalog) => Some(catalog),
        Err(error) => {
            eprintln!("vzctl-mcp: skills unavailable: {error}");
            None
        }
    }
}
