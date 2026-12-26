//! VM lifecycle: list, inspect, create, start/stop/restart, stats and delete.

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;
use serde_json::{json, Map, Value};

use super::params::VmIdParams;
use crate::api::encode_id;
use crate::util::{api_delete_json, api_json, api_post_json, api_worker_json};
use crate::VzctlMcp;

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct VmCreateParams {
    /// VM name. With `project` the runtime id becomes `project/vm_id`.
    vm_id: String,
    /// Pulled clone-safe alias such as `ubuntu-latest`, or a local sealed image path.
    from: String,
    /// Optional project prefix.
    project: Option<String>,
    /// vCPU count (default 2).
    cpus: Option<u32>,
    /// Memory, e.g. `2GiB` or `1024MiB` (default 1024 MiB).
    memory: Option<String>,
    /// Root disk size in GiB.
    disk_gib: Option<u32>,
    /// Network to attach (default network when omitted).
    network: Option<String>,
    /// Roles such as `docker` or `router`.
    #[serde(default)]
    roles: Vec<String>,
}

impl VmCreateParams {
    /// Maps to the supervisor `POST /v1/vms` body (camelCase, optional fields omitted).
    fn body(self) -> Value {
        let mut body = Map::new();
        body.insert("id".into(), json!(self.vm_id));
        body.insert("from".into(), json!(self.from));
        let optional = [
            ("project", self.project.map(Value::from)),
            ("cpus", self.cpus.map(Value::from)),
            ("memory", self.memory.map(Value::from)),
            ("diskGib", self.disk_gib.map(Value::from)),
            ("network", self.network.map(Value::from)),
        ];
        for (key, value) in optional {
            if let Some(value) = value {
                body.insert(key.into(), value);
            }
        }
        if !self.roles.is_empty() {
            body.insert("roles".into(), json!(self.roles));
        }
        Value::Object(body)
    }
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
struct VmDeleteParams {
    /// Runtime VM id (`project/vm` or flat id).
    vm_id: String,
    /// Pin deletion to the reviewed identity.instance_id from vm_inspect.
    instance_id: Option<String>,
    /// Allow a hard stop and removal with disconnected storage.
    #[serde(default)]
    force: bool,
}

#[tool_router(router = vms_router, vis = "pub(crate)")]
impl VzctlMcp {
    #[tool(
        description = "List runtime VMs with state, IPs, and attachments.",
        annotations(read_only_hint = true)
    )]
    fn vm_list(&self) -> Result<String, String> {
        if let Some(stack) = &self.project {
            let value = self.api.diagnostic_json("/v1/vms")?;
            return Ok(crate::util::json_pretty(&crate::project::vm_list(
                stack, &value,
            )?));
        }
        api_json(&self.api, "/v1/vms")
    }

    #[tool(
        description = "Inspect a VM (config, runtime, agent, serial log meta).",
        annotations(read_only_hint = true)
    )]
    fn vm_inspect(
        &self,
        Parameters(VmIdParams { vm_id }): Parameters<VmIdParams>,
    ) -> Result<String, String> {
        if let Some(stack) = &self.project {
            let value = self
                .api
                .diagnostic_json(&format!("/v1/vms/{}", encode_id(&vm_id)))?;
            if value["vm"]["id"] != vm_id || !crate::project::matches_vm(stack, &value, &vm_id) {
                return Err("unexpected VM identity".into());
            }
            use crate::project::select;
            let mut result = select(
                &value,
                &["apiVersion", "command", "status", "exit_code", "networks"],
            );
            result["vm"] = select(
                &value["vm"],
                &[
                    "id",
                    "state",
                    "graphics",
                    "managed-by",
                    "roles",
                    "resources",
                    "updated_at",
                ],
            );
            result["identity"] = select(&value["identity"], &["instance_id"]);
            result["agent"] = select(
                &value["agent"],
                &["state", "health", "version", "capabilities"],
            );
            return Ok(crate::util::json_pretty(&result));
        }
        api_worker_json(&self.api, &format!("/v1/vms/{}", encode_id(&vm_id)))
    }

    #[tool(
        description = "Guest-agent CPU/RAM/IOPS stats for a VM.",
        annotations(read_only_hint = true)
    )]
    fn vm_stats(
        &self,
        Parameters(VmIdParams { vm_id }): Parameters<VmIdParams>,
    ) -> Result<String, String> {
        self.vm_agent_read(
            &vm_id,
            &format!("/v1/vms/{}/stats", encode_id(&vm_id)),
            &[
                "cpu",
                "memory",
                "disk",
                "load1",
                "mem_used_pct",
                "top_process",
            ],
        )
    }

    #[tool(
        description = "Create a standalone VM from a pulled clone-safe image or a sealed base. Declare stack VMs in hypernetwork.config.yaml.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    fn vm_create(&self, Parameters(params): Parameters<VmCreateParams>) -> Result<String, String> {
        api_post_json(&self.api, "/v1/vms", Some(&params.body()))
    }

    #[tool(
        description = "Start a stopped VM.",
        annotations(
            read_only_hint = false,
            destructive_hint = false,
            idempotent_hint = true
        )
    )]
    fn vm_start(
        &self,
        Parameters(VmIdParams { vm_id }): Parameters<VmIdParams>,
    ) -> Result<String, String> {
        api_post_json(
            &self.api,
            &format!("/v1/vms/{}/start", encode_id(&vm_id)),
            None,
        )
    }

    #[tool(
        description = "Stop a running VM gracefully.",
        annotations(
            read_only_hint = false,
            destructive_hint = false,
            idempotent_hint = true
        )
    )]
    fn vm_stop(
        &self,
        Parameters(VmIdParams { vm_id }): Parameters<VmIdParams>,
    ) -> Result<String, String> {
        api_post_json(
            &self.api,
            &format!("/v1/vms/{}/stop", encode_id(&vm_id)),
            None,
        )
    }

    #[tool(
        description = "Restart a VM (graceful stop + start).",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    fn vm_restart(
        &self,
        Parameters(VmIdParams { vm_id }): Parameters<VmIdParams>,
    ) -> Result<String, String> {
        api_post_json(
            &self.api,
            &format!("/v1/vms/{}/restart", encode_id(&vm_id)),
            None,
        )
    }

    #[tool(
        description = "Delete a VM bundle including its disk. Irreversible; stack VMs come back on the next apply.",
        annotations(read_only_hint = false, destructive_hint = true)
    )]
    fn vm_delete(&self, Parameters(params): Parameters<VmDeleteParams>) -> Result<String, String> {
        let vm = encode_id(&params.vm_id);
        let force = params.force;
        let path = match params.instance_id {
            Some(id) if id.trim().is_empty() => return Err("instance_id must not be empty".into()),
            Some(id) => format!(
                "/v1/vms/{vm}/instance?instance_id={}&force={force}",
                encode_id(&id)
            ),
            None => format!("/v1/vms/{vm}?force={force}"),
        };
        api_delete_json(&self.api, &path)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn create_body_uses_supervisor_field_names_and_skips_unset() {
        let params = VmCreateParams {
            vm_id: "web".into(),
            from: "ubuntu".into(),
            project: Some("lab".into()),
            cpus: None,
            memory: Some("2GiB".into()),
            disk_gib: Some(20),
            network: None,
            roles: vec!["docker".into()],
        };
        assert_eq!(
            params.body(),
            json!({"id":"web","from":"ubuntu","project":"lab","memory":"2GiB","diskGib":20,"roles":["docker"]})
        );
    }
}
