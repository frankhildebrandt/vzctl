use rmcp::schemars::{self, JsonSchema};
use serde::Deserialize;
use std::collections::BTreeMap;

#[derive(Debug, Deserialize, JsonSchema)]
pub(super) struct StackVm {
    /// Absolute stack directory on the MCP host. See path in stack_list.
    pub stack_path: String,
    /// Short VM key under spec.vms with the docker role.
    pub vm: String,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct ContainerEntry {
    #[serde(flatten)]
    pub target: StackVm,
    /// Container key under the VM's containers.
    pub name: String,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct Build {
    /// Build context relative to the stack directory.
    context: String,
    /// Path within the context. Defaults to Dockerfile.
    dockerfile: Option<String>,
    target: Option<String>,
    #[serde(default)]
    args: BTreeMap<String, String>,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct ContainerAdd {
    #[serde(flatten)]
    pub target: StackVm,
    /// New container key.
    pub name: String,
    /// Registry image. Supply exactly one of image or build.
    image: Option<String>,
    /// Build the container image from a Dockerfile.
    build: Option<Build>,
    #[serde(default)]
    ports: Vec<String>,
    #[serde(default)]
    env: BTreeMap<String, String>,
    #[serde(default)]
    volumes: Vec<String>,
    restart: Option<String>,
}

impl ContainerAdd {
    pub(super) fn options(&self) -> Result<Vec<String>, String> {
        let mut args = Vec::new();
        append_values(&mut args, "--image", &self.image);
        if let Some(build) = &self.build {
            args.extend(["--build".into(), build.context.clone()]);
            append_values(&mut args, "--dockerfile", &build.dockerfile);
            append_values(&mut args, "--target", &build.target);
            append_pairs(&mut args, "--build-arg", &build.args)?;
        }
        append_values(&mut args, "--port", &self.ports);
        append_pairs(&mut args, "--env", &self.env)?;
        append_values(&mut args, "--volume", &self.volumes);
        append_values(&mut args, "--restart", &self.restart);
        Ok(args)
    }
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct ComposeEntry {
    #[serde(flatten)]
    pub target: StackVm,
    /// Compose file path as written in the stack config.
    pub file: String,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
enum ComposeBuild {
    Missing,
    Always,
    Never,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(super) struct ComposeAdd {
    #[serde(flatten)]
    pub target: StackVm,
    /// Compose file path relative to the stack directory.
    pub file: String,
    #[serde(default)]
    profiles: Vec<String>,
    /// Environment file paths relative to the stack directory.
    #[serde(default)]
    env_files: Vec<String>,
    /// Image build policy. Defaults to missing.
    build: Option<ComposeBuild>,
}

impl ComposeAdd {
    pub(super) fn options(&self) -> Vec<String> {
        let mut args = Vec::new();
        append_values(&mut args, "--profile", &self.profiles);
        append_values(&mut args, "--env-file", &self.env_files);
        if let Some(build) = &self.build {
            let policy = match build {
                ComposeBuild::Missing => "missing",
                ComposeBuild::Always => "always",
                ComposeBuild::Never => "never",
            };
            args.extend(["--build".into(), policy.into()]);
        }
        args
    }
}

fn append_values<'a>(
    args: &mut Vec<String>,
    flag: &str,
    values: impl IntoIterator<Item = &'a String>,
) {
    for value in values {
        args.extend([flag.into(), value.clone()]);
    }
}

/// Keep each map entry representable as one CLI KEY=VALUE argument.
fn append_pairs(
    args: &mut Vec<String>,
    flag: &str,
    pairs: &BTreeMap<String, String>,
) -> Result<(), String> {
    for (key, value) in pairs {
        if key.is_empty() || key.contains('=') {
            return Err(format!("{flag} requires a nonempty key without '='"));
        }
        args.extend([flag.into(), format!("{key}={value}")]);
    }
    Ok(())
}
