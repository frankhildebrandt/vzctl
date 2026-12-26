//! `hypernetwork.config.yaml` — schema ([`schema`]), validation
//! ([`validation`]), scaffolding/mutation ([`mutate`]), lossless writing
//! ([`writer`]) and the `vzctl validate` command ([`cli`]).
use std::path::{Path, PathBuf};

mod cli;
mod containers;
mod mutate;
mod schema;
mod sources;
mod validation;
mod writer;

#[cfg(test)]
pub(crate) use writer::serialize_environment_yaml;
pub(crate) use writer::{
    update_environment_file, update_file_locked, write_durable, write_environment_atomic,
    ConfigLock,
};

pub(crate) const CONFIG_FILE: &str = "hypernetwork.config.yaml";

pub(crate) fn config_path(path: &Path) -> PathBuf {
    if path.is_dir() {
        path.join(CONFIG_FILE)
    } else {
        path.to_path_buf()
    }
}

/// Directory holding the config file; a bare file name lives in `.`.
pub(crate) fn config_dir(path: &Path) -> PathBuf {
    config_path(path)
        .parent()
        .filter(|dir| !dir.as_os_str().is_empty())
        .unwrap_or(Path::new("."))
        .to_path_buf()
}

pub(crate) use cli::command;
pub(crate) use containers::{
    ComposeBuild, ComposeFile, ComposeFileOptions, ContainerBuild, ContainerConfig,
};
pub(crate) use mutate::{
    add_compose_file, add_container, add_mount, add_network, add_vm, add_volume,
    remove_compose_file, remove_container, remove_mount, remove_network, remove_vm, remove_volume,
    scaffold_environment, AddNetworkOptions, AddVmOptions,
};
pub(crate) use schema::{
    json_schema, CloneMode, ConfigApiVersion, ConfigKind, DataSourcesConfig, DnsConfig, DnsForward,
    Environment, ImageConfig, ImageRole, IngressRoute, IngressUpstream, Metadata,
    NatsDataSourceTypeConfig, NetworkBackend, NetworkConfig, NetworkMode, NetworkResilienceConfig,
    NetworkSpan, ObservabilityConfig, ObservabilityProbe, OidcMode, OidcSimpleUser, OidcUplink,
    OidcUplinkType, PortForward, ProbeExpect, Protocol, ResilienceConfig, Spec,
    SqlDataSourceTypeConfig, VmConfig, VmLogsConfig, VmMount, VmNetwork, VIRTIOFS_DEVICE_TAG,
};
pub(crate) use sources::{SourceConfig, SourceHooks, AUTO_BRANCH};
#[cfg(test)]
pub(crate) use validation::validate_source;
pub(crate) use validation::{
    checked_volume_path, collect_port_forwards, is_valid_systemd_unit,
    journald_units_for_runtime_vm, parse_port_forward, split_runtime_vm_id, unsupported_settings,
    valid_dns_label, valid_volume_name, validate_ingress_host, validate_path,
    validate_source_with_base, ValidationIssue, UNSUPPORTED_HOST_MODE,
};

#[cfg(test)]
mod tests;
