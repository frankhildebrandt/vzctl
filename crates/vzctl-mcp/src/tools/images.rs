//! Base images: list, pull, bake and seal (all mutations run as supervisor jobs).

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;
use serde_json::json;

use crate::api::encode_id;
use crate::util::{api_json, api_post_json};
use crate::VzctlMcp;

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct ImageAliasParams {
    /// Image alias, e.g. `ubuntu`, `debian`, `alpine` (see `image_list`).
    alias: String,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct ImageTagParams {
    /// Image alias, e.g. `ubuntu`.
    alias: String,
    /// Artefact tag pinned by `spec.images.*.tag`, e.g. `v1`.
    tag: String,
    /// Rebuild even when the tag already exists.
    #[serde(default)]
    force: bool,
}

impl VzctlMcp {
    fn image_job(
        &self,
        alias: &str,
        action: &str,
        body: Option<serde_json::Value>,
    ) -> Result<String, String> {
        let path = format!("/v1/images/{}/{action}", encode_id(alias));
        api_post_json(&self.api, &path, body.as_ref())
    }
}

#[tool_router(router = images_router, vis = "pub(crate)")]
impl VzctlMcp {
    #[tool(
        description = "List known image aliases and local pulled/baked/sealed artefacts.",
        annotations(read_only_hint = true)
    )]
    fn image_list(&self) -> Result<String, String> {
        api_json(&self.api, "/v1/images")
    }

    #[tool(
        description = "Pull an ARM64 cloud image for an alias. Returns jobId — poll job_status.",
        annotations(
            read_only_hint = false,
            destructive_hint = false,
            idempotent_hint = true
        )
    )]
    fn image_pull(
        &self,
        Parameters(ImageAliasParams { alias }): Parameters<ImageAliasParams>,
    ) -> Result<String, String> {
        self.image_job(&alias, "pull", None)
    }

    #[tool(
        description = "Bake a pulled image (guest agent, cloud-init) under a tag. Returns jobId — poll job_status.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    fn image_bake(
        &self,
        Parameters(ImageTagParams { alias, tag, force }): Parameters<ImageTagParams>,
    ) -> Result<String, String> {
        self.image_job(&alias, "bake", Some(json!({ "tag": tag, "force": force })))
    }

    #[tool(
        description = "Seal a baked image tag into the read-only base used for linked clones. Returns jobId — poll job_status.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    fn image_seal(
        &self,
        Parameters(ImageTagParams { alias, tag, force }): Parameters<ImageTagParams>,
    ) -> Result<String, String> {
        self.image_job(&alias, "seal", Some(json!({ "tag": tag, "force": force })))
    }
}
