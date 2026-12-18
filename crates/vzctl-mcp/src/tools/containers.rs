//! Docker containers on a project's docker-role VM.

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;

use super::params::ProjectParams;
use crate::api::encode_id;
use crate::util::{api_json, api_post_json, json_pretty};
use crate::VzctlMcp;

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct ContainerParams {
    /// Project name (stack `metadata.name`).
    project: String,
    /// Container id or name from `docker_ps`.
    container: String,
}

impl VzctlMcp {
    fn container_path(project: &str, container: &str) -> String {
        format!(
            "/v1/projects/{}/containers/{}",
            encode_id(project),
            encode_id(container)
        )
    }

    fn container_action(&self, params: &ContainerParams, action: &str) -> Result<String, String> {
        let path = format!(
            "{}/{action}",
            Self::container_path(&params.project, &params.container)
        );
        api_post_json(&self.api, &path, None)
    }
}

#[tool_router(router = containers_router, vis = "pub(crate)")]
impl VzctlMcp {
    #[tool(
        description = "Read the default Docker VM state, resources, activity and last maintenance outcome. Does not start default/docker or change its idle timer.",
        annotations(read_only_hint = true)
    )]
    fn docker_default_status(&self) -> Result<String, String> {
        Ok(json_pretty(
            &self.api.diagnostic_json("/v1/docker/default")?,
        ))
    }

    #[tool(
        description = "List project containers with their source (stack, compose or manual). Compose rows include composeProject and service; Dockerfile builds include builtFrom.",
        annotations(read_only_hint = true)
    )]
    fn docker_ps(
        &self,
        Parameters(ProjectParams { project }): Parameters<ProjectParams>,
    ) -> Result<String, String> {
        api_json(
            &self.api,
            &format!("/v1/projects/{}/containers", encode_id(&project)),
        )
    }

    #[tool(
        description = "Inspect a Docker container.",
        annotations(read_only_hint = true)
    )]
    fn container_inspect(
        &self,
        Parameters(params): Parameters<ContainerParams>,
    ) -> Result<String, String> {
        api_json(
            &self.api,
            &Self::container_path(&params.project, &params.container),
        )
    }

    #[tool(
        description = "Start a Docker container.",
        annotations(
            read_only_hint = false,
            destructive_hint = false,
            idempotent_hint = true
        )
    )]
    fn container_start(
        &self,
        Parameters(params): Parameters<ContainerParams>,
    ) -> Result<String, String> {
        self.container_action(&params, "start")
    }

    #[tool(
        description = "Stop a Docker container.",
        annotations(
            read_only_hint = false,
            destructive_hint = false,
            idempotent_hint = true
        )
    )]
    fn container_stop(
        &self,
        Parameters(params): Parameters<ContainerParams>,
    ) -> Result<String, String> {
        self.container_action(&params, "stop")
    }

    #[tool(
        description = "Restart a Docker container.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    fn container_restart(
        &self,
        Parameters(params): Parameters<ContainerParams>,
    ) -> Result<String, String> {
        self.container_action(&params, "restart")
    }
}
