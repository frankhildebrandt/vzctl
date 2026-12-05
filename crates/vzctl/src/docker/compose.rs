//! Compose projects (`spec.vms.*.composeFiles`) brought up via the Docker context.
use super::bindings;
use super::exec::DockerSession;
use crate::config::{ComposeBuild, ComposeFile};
use sha2::{Digest, Sha256};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

/// Bring one Compose project up (`docker compose … up -d`) with the entry's
/// profiles, env files and build policy, plus a binding-mount override.
pub(super) fn ensure_compose_file(
    session: &DockerSession,
    config_dir: &Path,
    vm_key: &str,
    compose: &ComposeFile,
    bindings: &bindings::ContainerBindings,
    override_dir: &Path,
) -> Result<(), String> {
    let path = resolve(config_dir, compose.file());
    if !path.is_file() {
        return Err(format!("compose file not found: {}", path.display()));
    }
    let mut args = compose_args(config_dir, vm_key, compose);
    if let Some(override_path) = write_binding_override(vm_key, &path, bindings, override_dir)? {
        args.extend(["-f".into(), override_path.display().to_string()]);
    }
    args.extend(up_args(compose.build()));
    session
        .run(&format!("docker compose up for {}", path.display()), &args)
        .map(|_| ())
}

/// Stop and remove a Compose project by name (`down` without `-v`: named
/// volumes survive). Works without the Compose file, which may be gone.
pub(super) fn compose_down(session: &DockerSession, project: &str) -> Result<(), String> {
    session
        .run(
            &format!("docker compose down for {project}"),
            &[
                "compose".into(),
                "-p".into(),
                project.into(),
                "down".into(),
                "--remove-orphans".into(),
            ],
        )
        .map(|_| ())
}

fn resolve(config_dir: &Path, raw: &str) -> PathBuf {
    if Path::new(raw).is_absolute() {
        PathBuf::from(raw)
    } else {
        config_dir.join(raw)
    }
}

/// `docker compose` arguments up to the subcommand: file, project, project
/// directory, env files and profiles.
fn compose_args(config_dir: &Path, vm_key: &str, compose: &ComposeFile) -> Vec<String> {
    let path = resolve(config_dir, compose.file());
    let project_directory = path.parent().unwrap_or(config_dir).to_path_buf();
    let mut args = vec![
        "compose".into(),
        "-f".into(),
        path.display().to_string(),
        "-p".into(),
        compose.project_name(vm_key),
        "--project-directory".into(),
        project_directory.display().to_string(),
    ];
    for env_file in compose.env_files() {
        args.extend([
            "--env-file".into(),
            resolve(config_dir, env_file).display().to_string(),
        ]);
    }
    for profile in compose.profiles() {
        args.extend(["--profile".into(), profile.clone()]);
    }
    args
}

fn up_args(build: ComposeBuild) -> Vec<String> {
    let mut args = vec!["up".to_string(), "-d".to_string()];
    match build {
        ComposeBuild::Missing => {}
        ComposeBuild::Always => args.push("--build".into()),
        ComposeBuild::Never => args.push("--no-build".into()),
    }
    args
}

/// Write the read-only binding-mount override for services that consume
/// claims; `None` when no service of this file is a consumer.
fn write_binding_override(
    vm_key: &str,
    path: &Path,
    bindings: &bindings::ContainerBindings,
    override_dir: &Path,
) -> Result<Option<PathBuf>, String> {
    if bindings.is_empty() {
        return Ok(None);
    }
    let value = bindings::compose_override(&bindings::compose_services(path)?, bindings);
    if value["services"]
        .as_object()
        .is_none_or(|services| services.is_empty())
    {
        return Ok(None);
    }
    fs::create_dir_all(override_dir).map_err(|error| error.to_string())?;
    fs::set_permissions(override_dir, fs::Permissions::from_mode(0o700))
        .map_err(|error| error.to_string())?;
    let key = format!(
        "{:x}",
        Sha256::digest(format!("{vm_key}:{}", path.display()))
    );
    let override_path = override_dir.join(format!("{key}.json"));
    fs::write(
        &override_path,
        serde_json::to_vec(&value).map_err(|error| error.to_string())?,
    )
    .map_err(|error| error.to_string())?;
    Ok(Some(override_path))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn short_form_keeps_the_previous_compose_invocation() {
        let compose = ComposeFile::from("apps/compose.yaml");
        let mut args = compose_args(Path::new("/stack"), "docker", &compose);
        args.extend(up_args(compose.build()));
        assert_eq!(
            args,
            [
                "compose",
                "-f",
                "/stack/apps/compose.yaml",
                "-p",
                "docker-compose",
                "--project-directory",
                "/stack/apps",
                "up",
                "-d",
            ]
        );
    }

    #[test]
    fn long_form_passes_env_files_profiles_and_build_policy() {
        let compose: ComposeFile = serde_yaml::from_str(
            "file: compose.yaml\nprofiles: [dev]\nenvFiles: [.env]\nbuild: always\n",
        )
        .unwrap();
        let args = compose_args(Path::new("/stack"), "docker", &compose);
        assert!(args.ends_with(&[
            "--env-file".into(),
            "/stack/.env".into(),
            "--profile".into(),
            "dev".into(),
        ]));
        assert_eq!(up_args(compose.build()), ["up", "-d", "--build"]);
        assert_eq!(up_args(ComposeBuild::Never), ["up", "-d", "--no-build"]);
    }
}
