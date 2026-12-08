//! Long-running supervisor jobs (apply, down, image pull/bake/seal).

use rmcp::{handler::server::wrapper::Parameters, schemars, tool, tool_router};
use serde::Deserialize;

use crate::api::encode_id;
use crate::util::{api_json, api_post_json};
use crate::VzctlMcp;

#[derive(Debug, Deserialize, schemars::JsonSchema)]
struct JobIdParams {
    /// Job id returned by a job-starting tool.
    job_id: String,
}

#[tool_router(router = jobs_router, vis = "pub(crate)")]
impl VzctlMcp {
    #[tool(
        description = "Poll long-running supervisor job status (queued/running/succeeded/failed) and log lines.",
        annotations(read_only_hint = true)
    )]
    fn job_status(
        &self,
        Parameters(JobIdParams { job_id }): Parameters<JobIdParams>,
    ) -> Result<String, String> {
        api_json(&self.api, &format!("/v1/jobs/{}", encode_id(&job_id)))
    }

    #[tool(
        description = "Request cancellation of a running supervisor job.",
        annotations(
            read_only_hint = false,
            destructive_hint = false,
            idempotent_hint = true
        )
    )]
    fn job_cancel(
        &self,
        Parameters(JobIdParams { job_id }): Parameters<JobIdParams>,
    ) -> Result<String, String> {
        api_post_json(
            &self.api,
            &format!("/v1/jobs/{}/cancel", encode_id(&job_id)),
            None,
        )
    }
}
