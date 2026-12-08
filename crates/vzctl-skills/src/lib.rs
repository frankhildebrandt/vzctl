//! Agent skills bundled with vzctl.
//!
//! The same files back `vzctl skill --install-*` (local agent folders) and the
//! MCP skills extension served by `vzctl-mcp` (`skill://<name>/SKILL.md`).
//! Sources live in `crates/vzctl-skills/skills/<name>/`.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

/// One file of a bundled skill.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SkillFile {
    /// Skill folder name, equal to the `name:` frontmatter field.
    pub skill: &'static str,
    /// Path relative to the skill folder, e.g. `SKILL.md`.
    pub path: &'static str,
    /// File contents.
    pub body: &'static str,
}

macro_rules! skill_file {
    ($skill:literal, $path:literal) => {
        SkillFile {
            skill: $skill,
            path: $path,
            body: include_str!(concat!("../skills/", $skill, "/", $path)),
        }
    };
}

/// Every bundled file, grouped by skill; each skill starts with its `SKILL.md`.
pub const FILES: &[SkillFile] = &[
    skill_file!("vzctl", "SKILL.md"),
    skill_file!("vzctl", "cli.md"),
    skill_file!("vzctl", "yaml.md"),
    skill_file!("vzctl", "mcp.md"),
    skill_file!("vzctl", "example.yaml"),
    skill_file!("vzctl-services", "SKILL.md"),
    skill_file!("vzctl-stacks", "SKILL.md"),
    skill_file!("vzctl-vm-debug", "SKILL.md"),
    skill_file!("vzctl-images", "SKILL.md"),
];

/// Names of all bundled skills in bundle order.
pub fn skill_names() -> Vec<&'static str> {
    let mut names: Vec<&'static str> = Vec::new();
    for file in FILES {
        if !names.contains(&file.skill) {
            names.push(file.skill);
        }
    }
    names
}

/// Writes every bundled skill below `root` as `<root>/<skill>/<path>`.
///
/// Returns the written skill folders. Existing files are overwritten so the
/// installed copy always matches the running binary.
pub fn write_all(root: &Path) -> io::Result<Vec<PathBuf>> {
    let mut folders = Vec::new();
    for file in FILES {
        let folder = root.join(file.skill);
        let target = folder.join(file.path);
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(&target, file.body)?;
        if !folders.contains(&folder) {
            folders.push(folder);
        }
    }
    Ok(folders)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_skill_has_matching_frontmatter() {
        for name in skill_names() {
            let skill = FILES
                .iter()
                .find(|file| file.skill == name && file.path == "SKILL.md")
                .unwrap_or_else(|| panic!("{name} lacks SKILL.md"));
            assert!(
                skill.body.starts_with("---\n"),
                "{name}: SKILL.md must start with frontmatter"
            );
            assert!(
                skill.body.contains(&format!("\nname: {name}\n")),
                "{name}: frontmatter name must equal the folder"
            );
            assert!(
                skill.body.contains("\ndescription:"),
                "{name}: description missing"
            );
        }
    }

    #[test]
    fn write_all_materialises_every_file() {
        let root = std::env::temp_dir().join(format!("vzctl-skills-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let folders = write_all(&root).unwrap();
        assert_eq!(folders.len(), skill_names().len());
        for file in FILES {
            let written = fs::read_to_string(root.join(file.skill).join(file.path)).unwrap();
            assert_eq!(written, file.body);
        }
        let _ = fs::remove_dir_all(&root);
    }
}
