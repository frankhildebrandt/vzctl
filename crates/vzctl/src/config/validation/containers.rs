//! Validation of Docker workloads on docker-role VMs: Compose files and
//! declared containers (image or Dockerfile build).
use super::*;
use crate::config::{ComposeFile, ContainerBuild, ContainerConfig};
use crate::host_paths::HostPathPolicy;

/// Validate `composeFiles` and `containers` of one VM; both need the docker role.
pub(super) fn validate_vm_containers(
    vm_name: &str,
    vm: &VmConfig,
    vm_base: &str,
    config_dir: Option<&Path>,
    issues: &mut Vec<ValidationIssue>,
) {
    if !vm.roles.iter().any(|role| role == "docker") {
        reject_without_docker_role(vm_name, vm, vm_base, issues);
        return;
    }
    let mut projects = BTreeSet::new();
    for (index, compose) in vm.compose_files.iter().enumerate() {
        let base = format!("{vm_base}.composeFiles[{index}]");
        validate_compose_file(compose, &base, config_dir, issues);
        let project = compose.project_name(vm_name);
        if !projects.insert(project.clone()) {
            issues.push(ValidationIssue::new(
                base,
                format!(
                    "Compose project {project:?} is already used by another entry; rename the file"
                ),
                "semantic",
            ));
        }
    }
    for (name, container) in &vm.containers {
        let base = json_path_key(&format!("{vm_base}.containers"), name);
        validate_container(name, container, &base, config_dir, issues);
    }
}

fn reject_without_docker_role(
    vm_name: &str,
    vm: &VmConfig,
    vm_base: &str,
    issues: &mut Vec<ValidationIssue>,
) {
    for (field, present) in [
        ("composeFiles", !vm.compose_files.is_empty()),
        ("containers", !vm.containers.is_empty()),
    ] {
        if present {
            issues.push(ValidationIssue::new(
                format!("{vm_base}.{field}"),
                format!("{field} requires roles to include docker (VM {vm_name})"),
                "semantic",
            ));
        }
    }
}

/// A Compose entry: its file and env files exist; profiles are Compose names.
fn validate_compose_file(
    compose: &ComposeFile,
    base: &str,
    config_dir: Option<&Path>,
    issues: &mut Vec<ValidationIssue>,
) {
    let file_path = match compose {
        ComposeFile::Path(_) => base.to_string(),
        ComposeFile::Options(_) => format!("{base}.file"),
    };
    require_file(
        compose.file(),
        "compose file",
        &file_path,
        config_dir,
        issues,
    );
    for (index, env_file) in compose.env_files().iter().enumerate() {
        let path = format!("{base}.envFiles[{index}]");
        require_file(env_file, "env file", &path, config_dir, issues);
    }
    for (index, profile) in compose.profiles().iter().enumerate() {
        if !valid_compose_profile(profile) {
            issues.push(ValidationIssue::new(
                format!("{base}.profiles[{index}]"),
                format!("invalid Compose profile {profile:?}; use [a-zA-Z0-9][a-zA-Z0-9_.-]*"),
                "semantic",
            ));
        }
    }
}

/// Report an empty path, or a path that is no file when the config dir is known.
fn require_file(
    raw: &str,
    what: &str,
    path: &str,
    config_dir: Option<&Path>,
    issues: &mut Vec<ValidationIssue>,
) {
    if raw.trim().is_empty() {
        issues.push(ValidationIssue::new(
            path,
            format!("{what} path must not be empty"),
            "semantic",
        ));
        return;
    }
    // Without config_dir (inline tests) skip existence checks.
    let Some(resolved) = resolve_volume_path(raw, config_dir) else {
        return;
    };
    if !resolved.is_file() {
        issues.push(ValidationIssue::new(
            path,
            format!("{what} not found: {}", resolved.display()),
            "semantic",
        ));
    }
}

fn valid_compose_profile(profile: &str) -> bool {
    profile.bytes().enumerate().all(|(index, byte)| {
        byte.is_ascii_alphanumeric() || (index > 0 && matches!(byte, b'_' | b'.' | b'-'))
    }) && !profile.is_empty()
}

fn validate_container(
    name: &str,
    container: &ContainerConfig,
    base: &str,
    config_dir: Option<&Path>,
    issues: &mut Vec<ValidationIssue>,
) {
    if !valid_container_name(name) {
        issues.push(ValidationIssue::new(
            base,
            "container name must be 1-63 ASCII characters: alphanumeric, underscore, dot, or dash",
            "semantic",
        ));
    }
    if !valid_dns_label(name) {
        issues.push(ValidationIssue::new(
            base,
            "container DNS name must be lowercase a-z, 0-9, hyphen; never svc",
            "semantic",
        ));
    }
    validate_container_image(container, base, config_dir, issues);
    for (index, publish) in container.ports.iter().enumerate() {
        if let Err(message) = validate_container_publish(publish) {
            issues.push(ValidationIssue::new(
                format!("{base}.ports[{index}]"),
                message,
                "semantic",
            ));
        }
    }
    for (index, volume) in container.volumes.iter().enumerate() {
        if let Err(message) = validate_container_volume(volume, config_dir) {
            issues.push(ValidationIssue::new(
                format!("{base}.volumes[{index}]"),
                message,
                "semantic",
            ));
        }
    }
    if let Some(restart) = &container.restart {
        if !valid_restart_policy(restart) {
            issues.push(ValidationIssue::new(
                format!("{base}.restart"),
                format!(
                    "unsupported restart policy {restart:?}; allowed: no, always, on-failure, unless-stopped"
                ),
                "semantic",
            ));
        }
    }
}

/// Exactly one of `image` or `build` names the container's image.
fn validate_container_image(
    container: &ContainerConfig,
    base: &str,
    config_dir: Option<&Path>,
    issues: &mut Vec<ValidationIssue>,
) {
    match (&container.image, &container.build) {
        (Some(_), Some(_)) => issues.push(ValidationIssue::new(
            base,
            "container sets both image and build; use exactly one",
            "semantic",
        )),
        (None, None) => issues.push(ValidationIssue::new(
            base,
            "container needs image or build",
            "semantic",
        )),
        (Some(image), None) if image.trim().is_empty() => issues.push(ValidationIssue::new(
            format!("{base}.image"),
            "container image must not be empty",
            "semantic",
        )),
        (Some(_), None) => {}
        (None, Some(build)) => {
            validate_container_build(build, &format!("{base}.build"), config_dir, issues)
        }
    }
}

/// The build context passes the host path policy and holds the Dockerfile.
fn validate_container_build(
    build: &ContainerBuild,
    base: &str,
    config_dir: Option<&Path>,
    issues: &mut Vec<ValidationIssue>,
) {
    if build.dockerfile().trim().is_empty() {
        issues.push(ValidationIssue::new(
            format!("{base}.dockerfile"),
            "dockerfile must not be empty",
            "semantic",
        ));
    }
    if build
        .target
        .as_deref()
        .is_some_and(|target| target.trim().is_empty())
    {
        issues.push(ValidationIssue::new(
            format!("{base}.target"),
            "build target must not be empty",
            "semantic",
        ));
    }
    if build.args.keys().any(|key| key.trim().is_empty()) {
        issues.push(ValidationIssue::new(
            format!("{base}.args"),
            "build arg names must not be empty",
            "semantic",
        ));
    }
    let context_path = format!("{base}.context");
    if build.context.trim().is_empty() {
        issues.push(ValidationIssue::new(
            context_path,
            "build context must not be empty",
            "semantic",
        ));
        return;
    }
    if config_dir.is_none() && !Path::new(&build.context).is_absolute() {
        // Relative path without config dir (string-only validate): skip
        // existence and trust-boundary checks.
        return;
    }
    let context = match HostPathPolicy::from_env().check_volume(&build.context, config_dir) {
        Ok(context) => context,
        Err(message) => {
            issues.push(ValidationIssue::new(context_path, message, "semantic"));
            return;
        }
    };
    let dockerfile = context.join(build.dockerfile());
    if !dockerfile.is_file() {
        issues.push(ValidationIssue::new(
            format!("{base}.dockerfile"),
            format!("Dockerfile not found: {}", dockerfile.display()),
            "semantic",
        ));
    }
}

fn valid_container_name(name: &str) -> bool {
    (1..=63).contains(&name.len())
        && name.bytes().enumerate().all(|(index, byte)| {
            byte.is_ascii_alphanumeric() || (index > 0 && matches!(byte, b'_' | b'.' | b'-'))
        })
}

fn valid_restart_policy(policy: &str) -> bool {
    matches!(policy, "no" | "always" | "on-failure" | "unless-stopped")
        || policy.starts_with("on-failure:")
}

/// Validate a Docker `-p` publish string (`80`, `8080:80`, `127.0.0.1:8080:80`, optional `/tcp`).
fn validate_container_publish(raw: &str) -> Result<(), String> {
    let without_proto = raw.split('/').next().unwrap_or(raw);
    if without_proto.is_empty() {
        return Err("publish spec must not be empty".into());
    }
    let parts = without_proto.split(':').collect::<Vec<_>>();
    if !(1..=3).contains(&parts.len()) {
        return Err(format!(
            "invalid publish {raw:?}; expected PORT, HOST:CONTAINER, or IP:HOST:CONTAINER"
        ));
    }
    let container_port = parts.last().copied().unwrap_or("");
    if container_port.parse::<u16>().is_err() {
        return Err(format!("invalid container port in publish {raw:?}"));
    }
    if parts.len() >= 2 {
        let host_port = parts[parts.len() - 2];
        if host_port.parse::<u16>().is_err() {
            return Err(format!("invalid host port in publish {raw:?}"));
        }
    }
    if parts.len() == 3 {
        let bind = parts[0];
        if bind.parse::<Ipv4Addr>().is_err() && bind != "localhost" {
            return Err(format!(
                "invalid bind address in publish {raw:?}; use IPv4 or localhost"
            ));
        }
    }
    Ok(())
}

fn validate_container_volume(raw: &str, config_dir: Option<&Path>) -> Result<(), String> {
    let parts = raw.split(':').collect::<Vec<_>>();
    if parts.len() < 2 || parts.len() > 3 {
        return Err(format!(
            "invalid volume {raw:?}; expected HOST:CONTAINER or HOST:CONTAINER:ro|rw"
        ));
    }
    if parts[0].is_empty() || parts[1].is_empty() {
        return Err(format!(
            "invalid volume {raw:?}; host and container paths required"
        ));
    }
    if !parts[1].starts_with('/') {
        return Err(format!(
            "container volume target must be absolute: {:?}",
            parts[1]
        ));
    }
    if parts.len() == 3 && !matches!(parts[2], "ro" | "rw") {
        return Err(format!(
            "invalid volume mode {:?}; expected ro or rw",
            parts[2]
        ));
    }
    let host = parts[0];
    if let Some(resolved) = resolve_volume_path(host, config_dir) {
        // Parent may not exist yet; only reject empty host path after resolve.
        if resolved.as_os_str().is_empty() {
            return Err(format!("cannot resolve volume host path {host:?}"));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const FIXTURES: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/validate");

    fn build_fixture() -> String {
        fs::read_to_string(Path::new(FIXTURES).join("valid-docker-build.yaml")).unwrap()
    }

    /// Validate with the fixture dir as base. The host path policy reads
    /// `HOME`/`VZCTL_STATE_DIR`, so hold the global env lock.
    fn validate(source: &str) -> Result<Environment, Vec<ValidationIssue>> {
        let _env = crate::test_env::lock();
        validate_source_with_base(source, Some(Path::new(FIXTURES)))
    }

    fn issues_for(source: &str) -> Vec<ValidationIssue> {
        validate(source).unwrap_err()
    }

    fn has_issue(issues: &[ValidationIssue], path: &str, message: &str) -> bool {
        issues
            .iter()
            .any(|issue| issue.path.contains(path) && issue.message.contains(message))
    }

    #[test]
    fn dockerfile_builds_and_compose_long_form_validate() {
        let environment = validate(&build_fixture()).unwrap();
        let docker = &environment.spec.vms["docker"];
        assert_eq!(docker.compose_files[1].profiles(), ["dev"]);
        let build = docker.containers["api"].build.as_ref().unwrap();
        assert_eq!(build.context, "build/api");
        assert_eq!(build.target.as_deref(), Some("runtime"));
    }

    #[test]
    fn container_needs_exactly_one_of_image_or_build() {
        let both = build_fixture().replace(
            "        api:\n          build:",
            "        api:\n          image: app:1\n          build:",
        );
        assert!(has_issue(
            &issues_for(&both),
            "containers.api",
            "both image and build"
        ));
        let neither = build_fixture().replace(
            "          build:\n            context: build/api\n            target: runtime\n            args: { GREETING: hello }\n",
            "",
        );
        assert!(has_issue(
            &issues_for(&neither),
            "containers.api",
            "needs image or build"
        ));
    }

    #[test]
    fn build_context_and_dockerfile_must_exist() {
        let missing_context = build_fixture().replace("context: build/api", "context: build/nope");
        assert!(has_issue(
            &issues_for(&missing_context),
            "build.context",
            ""
        ));
        let missing_dockerfile = build_fixture().replace(
            "target: runtime",
            "target: runtime\n            dockerfile: Nope.Dockerfile",
        );
        assert!(has_issue(
            &issues_for(&missing_dockerfile),
            "build.dockerfile",
            "Dockerfile not found"
        ));
    }

    #[test]
    fn compose_env_files_profiles_and_project_names_are_checked() {
        let missing_env = build_fixture().replace("build/dev.env", "build/missing.env");
        assert!(has_issue(
            &issues_for(&missing_env),
            "envFiles[0]",
            "env file not found"
        ));
        let bad_profile = build_fixture().replace("profiles: [dev]", "profiles: [-dev]");
        assert!(has_issue(
            &issues_for(&bad_profile),
            "profiles[0]",
            "invalid Compose profile"
        ));
        let duplicate =
            build_fixture().replace("file: build/compose.dev.yaml", "file: compose.yaml");
        assert!(has_issue(
            &issues_for(&duplicate),
            "composeFiles[1]",
            "already used"
        ));
    }

    #[test]
    fn compose_long_form_rejects_unknown_fields() {
        let unknown =
            build_fixture().replace("build: always", "build: always\n          pull: true");
        assert!(!issues_for(&unknown).is_empty());
    }
}
