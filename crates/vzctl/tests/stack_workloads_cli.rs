//! `vzctl stack container|compose add|remove` against a copy of the
//! docker-containers fixture.
use serde_json::Value;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

const MARKER: &str = "# keep this comment";

/// Copy the docker fixture (config, compose file, build context) into a
/// fresh directory and mark the config with a comment.
fn stack(test: &str) -> PathBuf {
    let fixtures = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/validate");
    let root = std::env::temp_dir().join(format!("vzctl-{test}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    fs::create_dir_all(root.join("build/api")).unwrap();
    for file in [
        "compose.yaml",
        "build/api/Dockerfile",
        "build/dev.env",
        "build/compose.dev.yaml",
    ] {
        fs::copy(fixtures.join(file), root.join(file)).unwrap();
    }
    let config = fs::read_to_string(fixtures.join("valid-docker-containers.yaml")).unwrap();
    fs::write(
        root.join("hypernetwork.config.yaml"),
        format!("{MARKER}\n{config}"),
    )
    .unwrap();
    root
}

fn run(root: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .current_dir(root)
        .args(["stack"])
        .args(args)
        .args(["--format", "json"])
        .output()
        .unwrap()
}

fn config(root: &Path) -> String {
    fs::read_to_string(root.join("hypernetwork.config.yaml")).unwrap()
}

fn envelope(output: &Output) -> Value {
    serde_json::from_slice(&output.stdout).unwrap()
}

#[test]
fn container_add_and_remove_round_trip() {
    let root = stack("stack-container");
    let added = run(
        &root,
        &[
            "container",
            "add",
            "docker",
            "api",
            "--build",
            "build/api",
            "--build-arg",
            "GREETING=hi",
            "-p",
            "8080:8080",
        ],
    );
    assert!(added.status.success(), "{added:?}");
    assert_eq!(envelope(&added)["command"], "stack.container.add");
    let written = config(&root);
    assert!(written.starts_with(MARKER));
    assert!(written.contains("context: build/api"));
    assert!(written.contains("GREETING: hi"));
    assert!(!written.contains("null"), "{written}");

    let removed = run(&root, &["container", "remove", "docker", "api"]);
    assert!(removed.status.success(), "{removed:?}");
    assert!(!config(&root).contains("build/api"));
    assert!(config(&root).contains("redis:7-alpine"));
}

#[test]
fn container_add_rejects_duplicates_and_non_docker_vms() {
    let root = stack("stack-container-invalid");
    let before = config(&root);
    for args in [
        ["container", "add", "docker", "redis", "--image", "redis:8"],
        ["container", "add", "missing", "web", "--image", "nginx"],
    ] {
        let output = run(&root, &args);
        assert_eq!(output.status.code(), Some(3), "{output:?}");
        assert_eq!(envelope(&output)["status"], "fail");
    }
    assert_eq!(config(&root), before);
}

#[test]
fn container_add_requires_exactly_one_image_source() {
    let root = stack("stack-container-usage");
    for args in [
        vec!["container", "add", "docker", "web"],
        vec![
            "container",
            "add",
            "docker",
            "web",
            "--image",
            "nginx",
            "--build",
            "build/api",
        ],
        vec![
            "container",
            "add",
            "docker",
            "web",
            "--image",
            "nginx",
            "--target",
            "x",
        ],
    ] {
        let output = run(&root, &args);
        assert_eq!(output.status.code(), Some(2), "{output:?}");
    }
}

#[test]
fn compose_add_writes_short_or_long_form_and_removes() {
    let root = stack("stack-compose");
    let long = run(
        &root,
        &[
            "compose",
            "add",
            "docker",
            "build/compose.dev.yaml",
            "--profile",
            "dev",
            "--env-file",
            "build/dev.env",
            "--build",
            "always",
        ],
    );
    assert!(long.status.success(), "{long:?}");
    assert_eq!(
        envelope(&long)["composeFile"]["file"],
        "build/compose.dev.yaml"
    );
    let written = config(&root);
    assert!(written.contains("file: build/compose.dev.yaml"));
    assert!(written.contains("build: always"));

    let duplicate = run(&root, &["compose", "add", "docker", "compose.yaml"]);
    assert_eq!(duplicate.status.code(), Some(3), "{duplicate:?}");

    let removed = run(&root, &["compose", "remove", "docker", "compose.yaml"]);
    assert!(removed.status.success(), "{removed:?}");
    let short = run(&root, &["compose", "add", "docker", "compose.yaml"]);
    assert!(short.status.success(), "{short:?}");
    assert_eq!(envelope(&short)["composeFile"], "compose.yaml");
    assert!(config(&root).contains("- compose.yaml"));
}

#[test]
fn compose_add_rejects_unknown_build_policy() {
    let root = stack("stack-compose-usage");
    let output = run(
        &root,
        &[
            "compose",
            "add",
            "docker",
            "compose.yaml",
            "--build",
            "sometimes",
        ],
    );
    assert_eq!(output.status.code(), Some(2), "{output:?}");
}
