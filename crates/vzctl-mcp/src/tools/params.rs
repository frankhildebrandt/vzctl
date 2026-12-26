//! Parameter structs shared by several tool groups.

use rmcp::schemars;
use serde::Deserialize;

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub(crate) struct VmIdParams {
    /// Runtime VM id (`project/vm` or flat id).
    pub vm_id: String,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub(crate) struct StackIdParams {
    /// Stack registry id (usually directory basename), see `stack_list`.
    pub stack_id: String,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub(crate) struct ProjectParams {
    /// Runtime project (stack `spec.project` or `default`).
    pub project: String,
}

#[derive(Debug, Deserialize, schemars::JsonSchema)]
pub(crate) struct StackPathParams {
    /// Local stack directory containing hypernetwork.config.yaml.
    pub stack_path: String,
}
