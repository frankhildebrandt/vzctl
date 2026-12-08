//! Edit Docker declarations through the CLI's validated, locked config writer.

mod params;

use params::{ComposeAdd, ComposeEntry, ContainerAdd, ContainerEntry, StackVm};
use rmcp::{handler::server::wrapper::Parameters, tool, tool_router};
use std::path::Path;
use std::time::Duration;

use crate::{VzctlCli, VzctlMcp};

impl StackVm {
    /// Run one config edit. Everything after `--` is a literal VM key, name or path.
    fn edit(
        &self,
        cli: &VzctlCli,
        verb: [&str; 2],
        entry: &str,
        options: Vec<String>,
    ) -> Result<String, String> {
        let directory = Path::new(&self.stack_path);
        if !directory.is_absolute() {
            return Err("stack_path must be the absolute stack directory on the MCP host".into());
        }
        let config = directory.join("hypernetwork.config.yaml");
        let mut args = vec!["stack".into(), verb[0].into(), verb[1].into()];
        args.extend(options);
        args.extend([
            "-C".into(),
            config.display().to_string(),
            "--format".into(),
            "json".into(),
            "--".into(),
            self.vm.clone(),
            entry.into(),
        ]);
        cli.run_envelope(&args, Duration::from_secs(30))
    }
}

#[tool_router(router = stack_workloads_router, vis = "pub(crate)")]
impl VzctlMcp {
    #[tool(
        description = "Declare a container on a Docker VM in hypernetwork.config.yaml. Supply exactly one of image or build. Run stack_diff and stack_apply to deploy.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    fn stack_container_add(
        &self,
        Parameters(params): Parameters<ContainerAdd>,
    ) -> Result<String, String> {
        let options = params.options()?;
        params
            .target
            .edit(&self.cli, ["container", "add"], &params.name, options)
    }

    #[tool(
        description = "Remove a container declaration from hypernetwork.config.yaml. The next stack_apply removes the managed container.",
        annotations(read_only_hint = false, destructive_hint = true)
    )]
    fn stack_container_remove(
        &self,
        Parameters(params): Parameters<ContainerEntry>,
    ) -> Result<String, String> {
        params
            .target
            .edit(&self.cli, ["container", "remove"], &params.name, vec![])
    }

    #[tool(
        description = "Add a Docker Compose file to a Docker VM in hypernetwork.config.yaml. Run stack_diff and stack_apply to deploy.",
        annotations(read_only_hint = false, destructive_hint = false)
    )]
    fn stack_compose_add(
        &self,
        Parameters(params): Parameters<ComposeAdd>,
    ) -> Result<String, String> {
        let options = params.options();
        params
            .target
            .edit(&self.cli, ["compose", "add"], &params.file, options)
    }

    #[tool(
        description = "Remove a Docker Compose entry from hypernetwork.config.yaml. The next stack_apply takes down its project and preserves its volumes.",
        annotations(read_only_hint = false, destructive_hint = true)
    )]
    fn stack_compose_remove(
        &self,
        Parameters(params): Parameters<ComposeEntry>,
    ) -> Result<String, String> {
        params
            .target
            .edit(&self.cli, ["compose", "remove"], &params.file, vec![])
    }
}
