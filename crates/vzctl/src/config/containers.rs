//! Docker workload types of a docker-role VM: declared containers
//! (`spec.vms.*.containers`) and Compose files (`spec.vms.*.composeFiles`).
//!
//! Serialized forms of configs written before Dockerfile builds and the
//! Compose long form must stay byte-identical: the reconciler compares the
//! stored VM spec JSON with the desired one.
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::Path;

/// Registry namespace of images built from a container's Dockerfile.
const LOCAL_IMAGE_REGISTRY: &str = "vzctl.local";

/// Declared container under a docker-role VM (`ensure_containers`, ensure-only).
/// Exactly one of `image` or `build` names the image it runs.
#[derive(Clone, Debug, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ContainerConfig {
    /// Image to run, e.g. `redis:7-alpine`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) image: Option<String>,
    /// Build the image from a Dockerfile instead of pulling `image`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) build: Option<ContainerBuild>,
    /// Docker publish specs, e.g. `"8080:80"` or `"127.0.0.1:8080:80"`.
    #[serde(default)]
    pub(crate) ports: Vec<String>,
    #[serde(default)]
    pub(crate) env: BTreeMap<String, String>,
    /// Bind mounts `host:container` or `host:container:ro` (host path relative to config).
    #[serde(default)]
    pub(crate) volumes: Vec<String>,
    #[serde(default)]
    pub(crate) restart: Option<String>,
    #[serde(default)]
    pub(crate) command: Vec<String>,
    #[serde(default)]
    pub(crate) workdir: Option<String>,
    #[serde(default)]
    pub(crate) user: Option<String>,
}

impl ContainerConfig {
    /// Image reference `docker run` starts: the declared `image`, or the local
    /// tag `vzctl.local/{vm}/{name}:latest` that a Dockerfile build produces.
    pub(crate) fn image_ref(&self, vm: &str, name: &str) -> String {
        match &self.image {
            Some(image) => image.clone(),
            None => format!("{LOCAL_IMAGE_REGISTRY}/{vm}/{name}:latest"),
        }
    }
}

/// Dockerfile build of a declared container. `context` is relative to the
/// stack config, `dockerfile` relative to `context`.
#[derive(Clone, Debug, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ContainerBuild {
    #[schemars(length(min = 1))]
    pub(crate) context: String,
    /// Defaults to `Dockerfile`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) dockerfile: Option<String>,
    /// `--build-arg` values.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub(crate) args: BTreeMap<String, String>,
    /// Multi-stage build target.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) target: Option<String>,
}

impl ContainerBuild {
    /// Dockerfile path relative to the build context.
    pub(crate) fn dockerfile(&self) -> &str {
        self.dockerfile.as_deref().unwrap_or("Dockerfile")
    }
}

/// Compose file of a docker-role VM: a bare path (short form) or a path
/// with options (long form).
#[derive(Clone, Debug, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(untagged)]
pub(crate) enum ComposeFile {
    Path(String),
    Options(ComposeFileOptions),
}

/// Long form of a Compose file entry. Paths are relative to the stack config.
#[derive(Clone, Debug, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ComposeFileOptions {
    #[schemars(length(min = 1))]
    pub(crate) file: String,
    /// Compose profiles to enable (`--profile`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) profiles: Vec<String>,
    /// Env files passed as `--env-file`.
    #[serde(default, rename = "envFiles", skip_serializing_if = "Vec::is_empty")]
    pub(crate) env_files: Vec<String>,
    #[serde(default, skip_serializing_if = "ComposeBuild::is_default")]
    pub(crate) build: ComposeBuild,
}

/// When `compose up` builds service images.
#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum ComposeBuild {
    /// Build only images that do not exist yet (Compose default).
    #[default]
    Missing,
    /// Rebuild on every apply (`--build`); unchanged layers come from cache.
    Always,
    /// Never build (`--no-build`).
    Never,
}

impl ComposeBuild {
    fn is_default(&self) -> bool {
        *self == Self::default()
    }
}

impl ComposeFile {
    /// Compose file path as written in the config.
    pub(crate) fn file(&self) -> &str {
        match self {
            Self::Path(file) => file,
            Self::Options(options) => &options.file,
        }
    }

    pub(crate) fn profiles(&self) -> &[String] {
        match self {
            Self::Path(_) => &[],
            Self::Options(options) => &options.profiles,
        }
    }

    pub(crate) fn env_files(&self) -> &[String] {
        match self {
            Self::Path(_) => &[],
            Self::Options(options) => &options.env_files,
        }
    }

    /// Compose project name `{vm}-{file stem}`, lowercased and sanitized.
    pub(crate) fn project_name(&self, vm: &str) -> String {
        let stem = Path::new(self.file())
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("compose");
        let raw = format!("{vm}-{stem}");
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

    pub(crate) fn build(&self) -> ComposeBuild {
        match self {
            Self::Path(_) => ComposeBuild::default(),
            Self::Options(options) => options.build,
        }
    }
}

impl From<&str> for ComposeFile {
    fn from(file: &str) -> Self {
        Self::Path(file.into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn short_form_and_image_containers_serialize_as_before() {
        let compose: Vec<ComposeFile> = serde_yaml::from_str("[compose.yaml]").unwrap();
        assert_eq!(
            serde_json::to_string(&compose).unwrap(),
            r#"["compose.yaml"]"#
        );
        let container: ContainerConfig = serde_yaml::from_str("image: redis:7\n").unwrap();
        assert_eq!(
            serde_json::to_string(&container).unwrap(),
            r#"{"image":"redis:7","ports":[],"env":{},"volumes":[],"restart":null,"command":[],"workdir":null,"user":null}"#
        );
    }

    #[test]
    fn long_form_compose_reads_options_and_defaults() {
        let compose: Vec<ComposeFile> = serde_yaml::from_str(
            "- compose.yaml\n- file: api/compose.yaml\n  profiles: [dev]\n  envFiles: [api/.env]\n  build: always\n",
        )
        .unwrap();
        assert_eq!(compose[0].build(), ComposeBuild::Missing);
        assert_eq!(compose[1].file(), "api/compose.yaml");
        assert_eq!(compose[1].profiles(), ["dev"]);
        assert_eq!(compose[1].env_files(), ["api/.env"]);
        assert_eq!(compose[1].build(), ComposeBuild::Always);
        assert!(serde_yaml::from_str::<ComposeFile>("file: a.yaml\nunknown: 1\n").is_err());
    }

    #[test]
    fn compose_project_name_sanitizes() {
        assert_eq!(
            ComposeFile::from("apps/Api/compose.yaml").project_name("Docker"),
            "docker-compose"
        );
    }

    #[test]
    fn built_containers_run_their_local_tag() {
        let container: ContainerConfig =
            serde_yaml::from_str("build: {context: ./api, target: runtime}\n").unwrap();
        let build = container.build.as_ref().unwrap();
        assert_eq!(build.dockerfile(), "Dockerfile");
        assert_eq!(
            container.image_ref("docker", "api"),
            "vzctl.local/docker/api:latest"
        );
    }
}
