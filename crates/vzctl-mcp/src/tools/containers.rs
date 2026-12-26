//! Docker containers on a project's docker-role VM.

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;
use serde_json::json;

use super::params::ProjectParams;
use crate::api::encode_id;
use crate::util::{api_delete_json, api_post_json, api_worker_json, json_pretty};
use crate::VzctlMcp;

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct ContainerParams {
    /// Runtime project (stack `spec.project` or `default`).
    project: String,
    /// Container id or name from `docker_ps`.
    container: String,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct ContainerRemoveParams {
    #[serde(flatten)]
    target: ContainerParams,
    /// Also stop and remove a running container. Defaults to false.
    #[serde(default)]
    force: bool,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct ContainerLogsParams {
    /// Runtime project (stack `spec.project` or `default`).
    project: String,
    /// Container id or name from `docker_ps`.
    container: String,
    /// Last lines to return, 1 to 5000 (default 500).
    tail: Option<u32>,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct DockerImageParams {
    /// Runtime project (stack `spec.project` or `default`).
    project: String,
    /// `reference` from `docker_image_list`.
    image: String,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct DockerVolumeParams {
    /// Runtime project (stack `spec.project` or `default`).
    project: String,
    /// Volume name from `docker_volume_list`.
    volume: String,
}

impl VzctlMcp {
    fn docker_read(&self, path: &str, field: &str) -> Result<String, String> {
        let Some(stack) = &self.project else {
            return api_worker_json(&self.api, path);
        };
        let data = self.api.diagnostic_json(path)?;
        let summary = &data["summary"];
        if summary["project"] != stack.target.project
            || data["exit_code"] != 0
            || summary.get(field).is_none()
        {
            return Err("Docker data unavailable".into());
        }
        let mut result =
            crate::project::select(&data, &["apiVersion", "command", "status", "exit_code"]);
        let mut scoped = crate::project::select(summary, &["project", "id"]);
        scoped[field] = match field {
            "inspect" => {
                let inspect = &summary["inspect"];
                let mut value =
                    crate::project::select(inspect, &["Id", "Name", "Image", "Created"]);
                // Docker's full State includes free-form health-check logs.
                if let Some(state) = inspect.get("State") {
                    value["State"] = crate::project::select(
                        state,
                        &[
                            "Status",
                            "Running",
                            "Paused",
                            "Restarting",
                            "OOMKilled",
                            "ExitCode",
                            "StartedAt",
                            "FinishedAt",
                        ],
                    );
                }
                value
            }
            "logs" => {
                let logs = summary["logs"].as_str().ok_or("invalid container logs")?;
                let tail = crate::logs::log_tail(logs.lines(), 500, None)?;
                let lines: Vec<_> = tail["lines"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|line| line.as_str())
                    .collect();
                scoped["truncated"] = tail["truncated"].clone();
                scoped["redacted"] = tail["redacted"].clone();
                json!(lines.join("\n"))
            }
            _ => summary[field].clone(),
        };
        result["summary"] = scoped;
        Ok(json_pretty(&result))
    }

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
        self.docker_read(
            &format!("/v1/projects/{}/containers", encode_id(&project)),
            "containers",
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
        self.docker_read(
            &Self::container_path(&params.project, &params.container),
            "inspect",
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

    #[tool(
        description = "Read the last log lines of a Docker container (stdout and stderr, with timestamps).",
        annotations(read_only_hint = true)
    )]
    fn container_logs(
        &self,
        Parameters(params): Parameters<ContainerLogsParams>,
    ) -> Result<String, String> {
        let path = Self::container_path(&params.project, &params.container);
        let tail = params.tail.unwrap_or(500);
        self.docker_read(&format!("{path}/logs?tail={tail}"), "logs")
    }

    #[tool(
        description = "Remove a Docker container. Running containers require explicit force. Volumes stay. A declared container returns with the next apply.",
        annotations(read_only_hint = false, destructive_hint = true)
    )]
    fn container_remove(
        &self,
        Parameters(ContainerRemoveParams { target, force }): Parameters<ContainerRemoveParams>,
    ) -> Result<String, String> {
        let mut path = Self::container_path(&target.project, &target.container);
        if force {
            path.push_str("?force=true");
        }
        api_delete_json(&self.api, &path)
    }

    #[tool(
        description = "List the Docker images of a project's Docker VM with size and number of containers. VM images: image_list.",
        annotations(read_only_hint = true)
    )]
    fn docker_image_list(
        &self,
        Parameters(ProjectParams { project }): Parameters<ProjectParams>,
    ) -> Result<String, String> {
        self.docker_read(
            &format!("/v1/projects/{}/images", encode_id(&project)),
            "images",
        )
    }

    #[tool(
        description = "Remove a Docker image. Fails while a container uses it.",
        annotations(read_only_hint = false, destructive_hint = true)
    )]
    fn docker_image_remove(
        &self,
        Parameters(params): Parameters<DockerImageParams>,
    ) -> Result<String, String> {
        let path = format!(
            "/v1/projects/{}/images/{}",
            encode_id(&params.project),
            encode_id(&params.image)
        );
        api_delete_json(&self.api, &path)
    }

    #[tool(
        description = "List the Docker volumes of a project's Docker VM with size and the containers that mount them.",
        annotations(read_only_hint = true)
    )]
    fn docker_volume_list(
        &self,
        Parameters(ProjectParams { project }): Parameters<ProjectParams>,
    ) -> Result<String, String> {
        self.docker_read(
            &format!("/v1/projects/{}/volumes", encode_id(&project)),
            "volumes",
        )
    }

    #[tool(
        description = "Delete a Docker volume and all its data. Fails while a container mounts it.",
        annotations(read_only_hint = false, destructive_hint = true)
    )]
    fn docker_volume_remove(
        &self,
        Parameters(params): Parameters<DockerVolumeParams>,
    ) -> Result<String, String> {
        let path = format!(
            "/v1/projects/{}/volumes/{}",
            encode_id(&params.project),
            encode_id(&params.volume)
        );
        api_delete_json(&self.api, &path)
    }
}
