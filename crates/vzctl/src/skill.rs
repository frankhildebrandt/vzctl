use std::env;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use crate::exit::{EXIT_INVALID_INPUT, EXIT_USAGE};

use vzctl_skills::FILES;

#[derive(Debug, Eq, PartialEq)]
enum Action {
    Print,
    Help,
    InstallLocal,
    InstallGlobal,
}

/// Print or install the bundled vzctl agent skills and their attachments.
pub(crate) fn command(args: impl Iterator<Item = String>) -> ExitCode {
    match parse_action(args) {
        Ok(Action::Help) => {
            crate::help::print_topic("skill");
            ExitCode::SUCCESS
        }
        Ok(Action::Print) => {
            print_skill();
            ExitCode::SUCCESS
        }
        Ok(Action::InstallLocal) => install(&local_skill_dir()),
        Ok(Action::InstallGlobal) => match global_skill_dir() {
            Ok(path) => install(&path),
            Err(message) => {
                eprintln!("{message}");
                ExitCode::from(EXIT_INVALID_INPUT)
            }
        },
        Err(message) => {
            eprintln!("{message}");
            ExitCode::from(EXIT_USAGE)
        }
    }
}

fn parse_action(args: impl Iterator<Item = String>) -> Result<Action, String> {
    let mut install_local = false;
    let mut install_global = false;
    for arg in args {
        match arg.as_str() {
            "-h" | "--help" | "help" => return Ok(Action::Help),
            "--install-local" => install_local = true,
            "--install-global" => install_global = true,
            other => return Err(format!("unknown skill option: {other}")),
        }
    }
    match (install_local, install_global) {
        (false, false) => Ok(Action::Print),
        (true, false) => Ok(Action::InstallLocal),
        (false, true) => Ok(Action::InstallGlobal),
        (true, true) => {
            Err("skill accepts only one of --install-local or --install-global".to_string())
        }
    }
}

/// Dump each bundled file to stdout with a `===== skill/path =====` separator.
fn print_skill() {
    for (index, file) in FILES.iter().enumerate() {
        if index > 0 {
            println!();
        }
        println!("===== {}/{} =====", file.skill, file.path);
        print!("{}", file.body);
        if !file.body.ends_with('\n') {
            println!();
        }
    }
}

fn local_skill_dir() -> PathBuf {
    PathBuf::from(".agents").join("skills")
}

fn global_skill_dir() -> Result<PathBuf, String> {
    let home = env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .ok_or("HOME must be set to an absolute path for --install-global")?;
    Ok(home.join(".agents").join("skills"))
}

/// Write every bundled skill below `root` as `<root>/<skill>/...`.
fn install(root: &Path) -> ExitCode {
    match vzctl_skills::write_all(root) {
        Ok(folders) => {
            for folder in folders {
                println!("wrote {}", folder.display());
            }
            ExitCode::SUCCESS
        }
        Err(error) => {
            eprintln!("cannot write skills to {}: {error}", root.display());
            ExitCode::from(EXIT_INVALID_INPUT)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_print_with_no_args() {
        assert_eq!(
            parse_action(Vec::<String>::new().into_iter()).unwrap(),
            Action::Print
        );
    }

    #[test]
    fn parse_install_flags() {
        assert_eq!(
            parse_action(["--install-local".into()].into_iter()).unwrap(),
            Action::InstallLocal
        );
        assert_eq!(
            parse_action(["--install-global".into()].into_iter()).unwrap(),
            Action::InstallGlobal
        );
    }

    #[test]
    fn parse_rejects_both_install_flags() {
        let error = parse_action(["--install-local".into(), "--install-global".into()].into_iter())
            .unwrap_err();
        assert!(error.contains("--install-local"));
    }

    #[test]
    fn parse_help_wins_over_install() {
        assert_eq!(
            parse_action(["--install-local".into(), "--help".into()].into_iter()).unwrap(),
            Action::Help
        );
    }

    #[test]
    fn bundled_files_use_skill_frontmatter() {
        let skill = FILES
            .iter()
            .find(|file| file.skill == "vzctl" && file.path == "SKILL.md")
            .map(|file| file.body)
            .unwrap();
        assert!(skill.contains("name: vzctl"));
        assert!(skill.contains("hypernetwork.config.yaml"));
    }

    #[test]
    fn bundled_example_validates() {
        crate::config::validate_source(include_str!(
            "../../vzctl-skills/skills/vzctl/example.yaml"
        ))
        .expect("bundled example.yaml must validate");
    }
}
