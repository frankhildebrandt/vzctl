//! Compose projects (`spec.vms.*.composeFiles`) brought up via the Docker context.
use super::bindings;
use super::exec::docker_output;
use sha2::{Digest, Sha256};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

pub(super) fn compose_project_name(vm_key: &str, compose_file: &str) -> String {
    let stem = Path::new(compose_file)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("compose");
    let raw = format!("{vm_key}-{stem}");
    let mut out = String::with_capacity(raw.len());
    for (index, byte) in raw.bytes().enumerate() {
        let ok = byte.is_ascii_lowercase()
            || byte.is_ascii_digit()
            || (index > 0 && matches!(byte, b'-' | b'_'));
        if ok {
            out.push(byte as char);
        } else if byte.is_ascii_uppercase() {
            out.push((byte as char).to_ascii_lowercase());
        } else if !out.ends_with('-') {
            out.push('-');
        }
    }
    let trimmed = out.trim_matches('-');
    if trimmed.is_empty() {
        "vzctl".into()
    } else {
        trimmed.to_string()
    }
}

pub(super) fn ensure_compose_file(
    context: &str,
    ssh_command: &str,
    config_dir: &Path,
    vm_key: &str,
    compose_file: &str,
    bindings: &bindings::ContainerBindings,
    override_dir: &Path,
) -> Result<(), String> {
    let path = if Path::new(compose_file).is_absolute() {
        PathBuf::from(compose_file)
    } else {
        config_dir.join(compose_file)
    };
    if !path.is_file() {
        return Err(format!("compose file not found: {}", path.display()));
    }
    let project_name = compose_project_name(vm_key, compose_file);
    let project_directory = path.parent().unwrap_or(config_dir).to_path_buf();
    let mut args = vec![
        "compose".into(),
        "-f".into(),
        path.display().to_string(),
        "-p".into(),
        project_name,
        "--project-directory".into(),
        project_directory.display().to_string(),
    ];
    if !bindings.is_empty() {
        let value = bindings::compose_override(&bindings::compose_services(&path)?, bindings);
        if value["services"]
            .as_object()
            .is_some_and(|services| !services.is_empty())
        {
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
            args.extend(["-f".into(), override_path.display().to_string()]);
        }
    }
    args.extend(["up".into(), "-d".into()]);
    let (code, _stdout, stderr) = docker_output(context, ssh_command, &args)?;
    if code != 0 {
        return Err(format!(
            "docker compose up failed for {}: {}",
            path.display(),
            stderr.trim()
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compose_project_name_sanitizes() {
        assert_eq!(
            compose_project_name("Docker", "apps/Api/compose.yaml"),
            "docker-compose"
        );
    }
}
