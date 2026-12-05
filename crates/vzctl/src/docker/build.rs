//! Dockerfile builds of declared containers (`containers.*.build`).
//!
//! `docker build` runs on the host against the project context, so the build
//! context travels over SSH to the Docker VM's engine. Every apply builds;
//! BuildKit's layer cache keeps unchanged builds cheap and the resulting image
//! ID decides whether the container is recreated.
use super::exec::DockerSession;
use crate::config::ContainerBuild;
use std::path::Path;

/// Build `tag` from `build` and return the resulting image ID.
pub(super) fn build_image(
    session: &DockerSession,
    config_dir: &Path,
    tag: &str,
    build: &ContainerBuild,
) -> Result<String, String> {
    session.run(
        &format!("docker build {tag}"),
        &build_args(config_dir, tag, build),
    )?;
    let id = session.run(
        &format!("docker image inspect {tag}"),
        &[
            "image".into(),
            "inspect".into(),
            "--format".into(),
            "{{.Id}}".into(),
            tag.into(),
        ],
    )?;
    let id = id.trim();
    if id.is_empty() {
        return Err(format!("docker build {tag} produced no image ID"));
    }
    Ok(id.to_string())
}

fn build_args(config_dir: &Path, tag: &str, build: &ContainerBuild) -> Vec<String> {
    let context = config_dir.join(&build.context);
    let mut args = vec![
        "build".into(),
        "--quiet".into(),
        "--tag".into(),
        tag.into(),
        "--file".into(),
        context.join(build.dockerfile()).display().to_string(),
    ];
    if let Some(target) = &build.target {
        args.extend(["--target".into(), target.clone()]);
    }
    for (key, value) in &build.args {
        args.extend(["--build-arg".into(), format!("{key}={value}")]);
    }
    args.push(context.display().to_string());
    args
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn build_args_carry_dockerfile_target_and_build_args() {
        let build: ContainerBuild = serde_yaml::from_str(
            "context: api\ndockerfile: docker/Dockerfile.dev\ntarget: runtime\nargs: {A: '1', B: two}\n",
        )
        .unwrap();
        assert_eq!(
            build_args(Path::new("/stack"), "vzctl.local/docker/api:latest", &build),
            [
                "build",
                "--quiet",
                "--tag",
                "vzctl.local/docker/api:latest",
                "--file",
                "/stack/api/docker/Dockerfile.dev",
                "--target",
                "runtime",
                "--build-arg",
                "A=1",
                "--build-arg",
                "B=two",
                "/stack/api",
            ]
        );
    }
}
