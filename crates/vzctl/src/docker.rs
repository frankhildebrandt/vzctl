//! Docker role support: SSH context, cloud-init, declarative containers,
//! Compose projects, container DNS, doctor and the `vzctl docker` CLI.

mod bindings;
mod build;
mod cli;
mod cloud_init;
mod compose;
mod containers;
mod context;
pub(crate) mod default_vm;
mod dns;
mod doctor;
mod exec;
mod manage;
mod origin;
mod project;
mod ps;
mod snapshot;
mod transport;
mod workloads;

pub(crate) use bindings::for_vm as binding_consumers;
pub(crate) use cli::command;
pub(crate) use cloud_init::{
    docker_role_cloud_config, ensure_docker_daemon_bip, load_user_cloud_init, merge_cloud_config,
    render_user_data,
};
pub(crate) use context::{ensure_context, ensure_ssh_keypair, remove_context};
pub(crate) use dns::collect_vm_container_dns;
pub(crate) use doctor::{default_project_check, doctor_check};
pub(crate) use manage::log_args;
pub(crate) use snapshot::{log_failure, LOG_INVENTORY};
pub(crate) use workloads::{ensure_vm_containers, remove_vm_workloads, DockerVm};

const API_VERSION: &str = "vzctl.dev/v1";
