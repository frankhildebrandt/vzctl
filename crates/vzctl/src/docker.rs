//! Docker role support: SSH context, cloud-init, declarative containers,
//! Compose projects, container DNS, doctor and the `vzctl docker` CLI.

mod bindings;
mod cli;
mod cloud_init;
mod compose;
mod containers;
mod context;
mod dns;
mod doctor;
mod exec;
mod transport;

pub(crate) use bindings::for_vm as binding_consumers;
pub(crate) use cli::command;
pub(crate) use cloud_init::{
    docker_role_cloud_config, ensure_docker_daemon_bip, load_user_cloud_init, merge_cloud_config,
    render_user_data,
};
pub(crate) use containers::ensure_vm_containers;
pub(crate) use context::{ensure_context, ensure_ssh_keypair, remove_context};
pub(crate) use dns::collect_vm_container_dns;
pub(crate) use doctor::doctor_check;

const API_VERSION: &str = "vzctl.dev/v1";
