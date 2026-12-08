//! Git sources of a stack (`spec.sources`): the stack repo itself and child
//! repos that the supervisor fetches, reports and updates (fast-forward only).
//!
//! The YAML only declares *what* is watched. Operational switches (auto-apply,
//! pause, hook trust) live host-side so toggling them never dirties a checkout.
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use std::time::Duration;

/// `branch` value that follows whatever branch a local checkout has checked out.
pub(crate) const AUTO_BRANCH: &str = "auto";

/// One watched Git checkout. Exactly one of `path` (existing local checkout,
/// relative to the config) or `url` (managed clone under the project state).
#[derive(Clone, Debug, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct SourceConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) url: Option<String>,
    /// Branch to track; `auto` (default for `path`) follows the checked-out branch.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) branch: Option<String>,
    /// Fetch interval such as `5m`; absent means manual checks only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) poll: Option<String>,
    #[serde(default, skip_serializing_if = "SourceHooks::is_empty")]
    pub(crate) hooks: SourceHooks,
}

/// Host commands run in the source's checkout around an update's apply.
/// They only run after the host trusted them (see the update gate).
#[derive(Clone, Debug, Default, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct SourceHooks {
    #[serde(default, rename = "preApply", skip_serializing_if = "Vec::is_empty")]
    pub(crate) pre_apply: Vec<String>,
    #[serde(default, rename = "postApply", skip_serializing_if = "Vec::is_empty")]
    pub(crate) post_apply: Vec<String>,
}

impl SourceHooks {
    pub(crate) fn is_empty(&self) -> bool {
        self.pre_apply.is_empty() && self.post_apply.is_empty()
    }
}

impl SourceConfig {
    /// The branch to track, or `None` when it follows the checked-out branch.
    pub(crate) fn fixed_branch(&self) -> Option<&str> {
        self.branch
            .as_deref()
            .filter(|branch| *branch != AUTO_BRANCH)
    }

    /// Parsed `poll` interval; `None` when polling is off or the value is invalid.
    pub(crate) fn poll_interval(&self) -> Option<Duration> {
        self.poll.as_deref().and_then(crate::units::parse_duration)
    }
}
