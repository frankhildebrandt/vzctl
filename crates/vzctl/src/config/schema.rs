//! `hypernetwork/v1` schema: the serde/JSON-schema types of
//! `hypernetwork.config.yaml` and the exported JSON schema.
use super::containers::{ComposeFile, ContainerConfig};
use schemars::{generate::SchemaSettings, JsonSchema, Schema};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Environment {
    #[serde(rename = "apiVersion")]
    pub(crate) api_version: ConfigApiVersion,
    pub(crate) kind: ConfigKind,
    pub(crate) metadata: Metadata,
    pub(crate) spec: Spec,
}

#[derive(Clone, Copy, Debug, Deserialize, JsonSchema, Serialize)]
pub(crate) enum ConfigApiVersion {
    #[serde(rename = "hypernetwork/v1")]
    HypernetworkV1,
}

#[derive(Clone, Copy, Debug, Deserialize, JsonSchema, Serialize)]
pub(crate) enum ConfigKind {
    Environment,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Metadata {
    #[schemars(regex(pattern = r"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$"))]
    pub(crate) name: String,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Spec {
    #[schemars(regex(pattern = r"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$"))]
    pub(crate) project: String,
    #[schemars(regex(
        pattern = r"^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*\.vz\.test$"
    ))]
    pub(crate) domain: String,
    pub(crate) dns: DnsConfig,
    /// Macs sharing this stack, by their `vzctl cluster init` name. Every VM
    /// then names its Mac in `host`. The order is part of the contract (it
    /// numbers the Macs in `span: cluster` networks): append only.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    #[schemars(
        length(max = 7),
        inner(regex(pattern = r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$"))
    )]
    pub(crate) hosts: Vec<String>,
    /// Host network/sleep recovery policy. Persisted by apply in the supervisor.
    #[serde(default)]
    pub(crate) resilience: ResilienceConfig,
    #[schemars(length(min = 1))]
    pub(crate) images: BTreeMap<String, ImageConfig>,
    #[schemars(length(min = 1))]
    pub(crate) networks: BTreeMap<String, NetworkConfig>,
    pub(crate) routes: Vec<RouteConfig>,
    pub(crate) policies: Vec<PolicyConfig>,
    /// Stack-level host port forwards, e.g. `"8080:web:80"` or `"127.0.0.1:5432:db:5432"`.
    #[serde(default)]
    pub(crate) ports: Vec<String>,
    /// Named host directories for virtiofs mounts (`name → path`, relative to config dir).
    #[serde(default)]
    pub(crate) volumes: BTreeMap<String, String>,
    /// Git checkouts the supervisor watches and fast-forwards (`name → source`).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub(crate) sources: BTreeMap<String, super::SourceConfig>,
    /// Local CA / trust rollout (v0.2).
    #[serde(default)]
    pub(crate) certs: Option<CertsConfig>,
    /// Caddy ingress on loopback (v0.2).
    #[serde(default)]
    pub(crate) ingress: Option<IngressConfig>,
    /// Embedded Dex OIDC (v0.2).
    #[serde(default)]
    pub(crate) oidc: Option<OidcConfig>,
    /// Stack probes executed by `stack status` / `doctor --stack`.
    #[serde(default)]
    pub(crate) observability: ObservabilityConfig,
    #[serde(default)]
    pub(crate) kubernetes: crate::kubernetes::KubernetesConfig,
    #[serde(default, rename = "serviceProviders")]
    pub(crate) service_providers: BTreeMap<String, crate::controllers::ProviderConfig>,
    #[serde(default, rename = "serviceClaims")]
    pub(crate) service_claims: BTreeMap<String, crate::controllers::ClaimConfig>,
    #[schemars(length(min = 1))]
    pub(crate) vms: BTreeMap<String, VmConfig>,
}

#[derive(Clone, Debug, Default, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ObservabilityConfig {
    #[serde(default)]
    pub(crate) probes: Vec<ObservabilityProbe>,
    #[serde(default, rename = "dataSources")]
    pub(crate) data_sources: DataSourcesConfig,
}

#[derive(Clone, Debug, Default, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct DataSourcesConfig {
    #[serde(default)]
    pub(crate) postgres: Option<SqlDataSourceTypeConfig>,
    #[serde(default)]
    pub(crate) mysql: Option<SqlDataSourceTypeConfig>,
    #[serde(default)]
    pub(crate) nats: Option<NatsDataSourceTypeConfig>,
}

impl DataSourcesConfig {
    pub(crate) fn is_empty(&self) -> bool {
        self.postgres.is_none() && self.mysql.is_none() && self.nats.is_none()
    }
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct SqlDataSourceTypeConfig {
    pub(crate) default: String,
    pub(crate) via: String,
    #[serde(default)]
    pub(crate) entries: BTreeMap<String, SqlDataSourceEntry>,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct SqlDataSourceEntry {
    pub(crate) host: String,
    pub(crate) port: u16,
    pub(crate) database: String,
    pub(crate) user: String,
    #[serde(default, rename = "passwordFile")]
    pub(crate) password_file: Option<String>,
    #[serde(default)]
    pub(crate) via: Option<String>,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct NatsDataSourceTypeConfig {
    pub(crate) default: String,
    pub(crate) via: String,
    #[serde(default)]
    pub(crate) entries: BTreeMap<String, NatsDataSourceEntry>,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct NatsDataSourceEntry {
    pub(crate) host: String,
    pub(crate) port: u16,
    #[serde(default)]
    pub(crate) user: Option<String>,
    #[serde(default, rename = "passwordFile")]
    pub(crate) password_file: Option<String>,
    #[serde(default, rename = "tokenFile")]
    pub(crate) token_file: Option<String>,
    #[serde(default, rename = "credsFile")]
    pub(crate) creds_file: Option<String>,
    #[serde(default)]
    pub(crate) via: Option<String>,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ObservabilityProbe {
    #[schemars(regex(pattern = r"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$"))]
    pub(crate) name: String,
    /// `host` or a VM key under `spec.vms`.
    pub(crate) from: String,
    pub(crate) target: String,
    pub(crate) expect: ProbeExpect,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ProbeExpect {
    Tcp,
    #[serde(alias = "http_2xx")]
    Http2xx,
    Dns,
}

#[derive(Clone, Debug, Default, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ResilienceConfig {
    #[serde(default)]
    pub(crate) network: NetworkResilienceConfig,
}

#[derive(Clone, Debug, Default, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct NetworkResilienceConfig {
    #[serde(default, rename = "egressProbe")]
    pub(crate) egress_probe: EgressProbeConfig,
    #[serde(default, rename = "restartVMsOnStuckEgress")]
    pub(crate) restart_vms_on_stuck_egress: bool,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct EgressProbeConfig {
    #[serde(default = "default_true")]
    pub(crate) enabled: bool,
    #[serde(default = "default_egress_probe_url")]
    pub(crate) url: String,
}

impl Default for EgressProbeConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            url: default_egress_probe_url(),
        }
    }
}

fn default_egress_probe_url() -> String {
    "https://captive.apple.com/".to_string()
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct CertsConfig {
    #[serde(default = "default_true")]
    pub(crate) enabled: bool,
    /// After CA rotate: reinject into running guests, or reboot them.
    #[serde(default, rename = "onRotate")]
    pub(crate) on_rotate: CertsOnRotate,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub(crate) enum CertsOnRotate {
    #[default]
    Reinject,
    Reboot,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct IngressConfig {
    #[serde(default = "default_true")]
    pub(crate) enabled: bool,
    /// Alpha/v0.2: only `127.0.0.1`.
    #[serde(default = "default_loopback")]
    pub(crate) bind: String,
    #[serde(default = "default_http_port", rename = "httpPort")]
    pub(crate) http_port: u16,
    #[serde(default = "default_https_port", rename = "httpsPort")]
    pub(crate) https_port: u16,
    /// Publish `{short}.localhost` host aliases for the same upstreams.
    #[serde(default = "default_true", rename = "hostAliases")]
    pub(crate) host_aliases: bool,
    #[serde(default = "default_true", rename = "redirectHttp")]
    pub(crate) redirect_http: bool,
    #[serde(default)]
    pub(crate) routes: Vec<IngressRoute>,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct IngressRoute {
    pub(crate) host: String,
    /// `vm:port` or `oidc:<port>` (Dex upstream on loopback).
    pub(crate) to: String,
    #[serde(default)]
    pub(crate) requires: Vec<String>,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct OidcConfig {
    #[serde(default = "default_true")]
    pub(crate) enabled: bool,
    #[serde(default)]
    pub(crate) mode: OidcMode,
    /// Canonical issuer URL — must be `https://auth.svc.{project}.vz.test` style (never `*.localhost`).
    pub(crate) issuer: String,
    #[serde(default = "default_oidc_listen")]
    pub(crate) listen: String,
    #[serde(default)]
    pub(crate) clients: OidcClients,
    /// Relative to config dir; bcrypt htpasswd-style file for Dex static passwords.
    #[serde(default, rename = "passwordFile")]
    pub(crate) password_file: Option<String>,
    /// Optional Dex OIDC connector (federator uplink). Partial fields override host defaults.
    #[serde(default)]
    pub(crate) uplink: Option<OidcUplink>,
    /// Dev users for `mode: oidc-simple` (username + email + optional custom claims).
    #[serde(default)]
    pub(crate) users: Vec<OidcSimpleUser>,
}

/// Picker user for `oidc-simple`. Extra YAML keys become OIDC claims.
#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
pub(crate) struct OidcSimpleUser {
    pub(crate) username: String,
    pub(crate) email: String,
    #[serde(flatten)]
    #[schemars(skip)]
    pub(crate) claims: std::collections::BTreeMap<String, Value>,
}

/// Dex upstream IdP connector. Secrets live in files, never inline.
#[derive(Clone, Debug, Default, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct OidcUplink {
    /// Connector kind. Omit in project overrides to inherit the host type.
    #[serde(default, rename = "type", skip_serializing_if = "Option::is_none")]
    pub(crate) uplink_type: Option<OidcUplinkType>,
    /// Required for `type: oidc` (generic OIDC issuer URL).
    #[serde(default)]
    pub(crate) issuer: Option<String>,
    /// Microsoft Entra tenant id, or `common` / `organizations` / `consumers`.
    #[serde(default)]
    pub(crate) tenant: Option<String>,
    #[serde(default, rename = "clientID")]
    pub(crate) client_id: Option<String>,
    /// Path to secret file, or `"host"` to use the host-default secret.
    #[serde(default, rename = "clientSecretFile")]
    pub(crate) client_secret_file: Option<String>,
    #[serde(default)]
    pub(crate) scopes: Option<Vec<String>>,
    #[serde(default, rename = "getUserInfo")]
    pub(crate) get_user_info: Option<bool>,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub(crate) enum OidcUplinkType {
    #[default]
    Oidc,
    Github,
    Microsoft,
    Discord,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub(crate) enum OidcMode {
    #[default]
    Embedded,
    /// Dev-only IdP: pick a user from a list, no passwords (see `users`).
    OidcSimple,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub(crate) enum OidcClients {
    #[default]
    Auto,
}

fn default_true() -> bool {
    true
}

fn default_loopback() -> String {
    "127.0.0.1".to_string()
}

fn default_http_port() -> u16 {
    80
}

fn default_https_port() -> u16 {
    443
}

fn default_oidc_listen() -> String {
    "127.0.0.1:5556".to_string()
}

/// Parsed ingress upstream target.
#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) enum IngressUpstream {
    Vm { name: String, port: u16 },
    Oidc { port: u16 },
}

impl IngressUpstream {
    pub(crate) fn parse(raw: &str) -> Result<Self, String> {
        let Some((left, right)) = raw.split_once(':') else {
            return Err("ingress route to must be vm:port or oidc:<port>".to_string());
        };
        if left.is_empty() || right.is_empty() {
            return Err("ingress route to must be vm:port or oidc:<port>".to_string());
        }
        let port: u16 = right
            .parse()
            .map_err(|_| format!("invalid port in ingress route to {raw:?}"))?;
        if port == 0 {
            return Err("ingress route port must be in 1...65535".to_string());
        }
        if left.eq_ignore_ascii_case("oidc") {
            Ok(Self::Oidc { port })
        } else {
            Ok(Self::Vm {
                name: left.to_string(),
                port,
            })
        }
    }
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct DnsConfig {
    pub(crate) enabled: bool,
    #[serde(rename = "hostResolver")]
    pub(crate) host_resolver: bool,
    #[serde(rename = "hostListen")]
    pub(crate) host_listen: String,
    pub(crate) forward: DnsForward,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct DnsForward {
    pub(crate) enabled: bool,
    pub(crate) upstream: String,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ImageConfig {
    pub(crate) from: String,
    pub(crate) role: ImageRole,
    /// Artifact pin for the sealed bake/seal product (`sealed/<alias>@<tag>.raw`).
    /// Omitted: boot the pulled upstream image unchanged (`clone_safe` aliases
    /// only); the guest agent installs from the NoCloud seed on first boot.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(
        length(min = 1, max = 64),
        regex(pattern = "^[A-Za-z0-9][A-Za-z0-9._-]*$")
    )]
    pub(crate) tag: Option<String>,
}

#[derive(Clone, Copy, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(rename_all = "kebab-case")]
pub(crate) enum ImageRole {
    Base,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct NetworkConfig {
    pub(crate) cidr: String,
    pub(crate) mode: NetworkMode,
    #[serde(default)]
    pub(crate) dhcp: bool,
    /// Host NAT / Internet egress via vmnet shared mode. When false, the
    /// network is host-only (`VMNET_HOST_MODE`); guests reach the Internet
    /// only via a router + `policies.allow` with `to: internet`.
    #[serde(default = "default_true", rename = "natEgress")]
    pub(crate) nat_egress: bool,
    /// `vmnet` (default): real custom-vmnet. `docker`: logical subnet on a
    /// Docker+Router VM (`docker0` bip = `.2`); no vmnet handle.
    #[serde(default, rename = "backend")]
    pub(crate) backend: NetworkBackend,
    /// `local` (default): this network exists per Mac. `cluster`: one network
    /// across all Macs in `spec.hosts`.
    #[serde(default, skip_serializing_if = "NetworkSpan::is_local")]
    pub(crate) span: NetworkSpan,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub(crate) enum NetworkSpan {
    #[default]
    Local,
    Cluster,
}

impl NetworkSpan {
    pub(crate) fn is_local(&self) -> bool {
        *self == Self::Local
    }
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub(crate) enum NetworkBackend {
    #[default]
    Vmnet,
    Docker,
}

/// Only `shared` exists. `host` never had an effect; it stays readable so that
/// existing stacks can be stopped and removed (see `unsupported_settings`).
#[derive(Clone, Copy, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(rename_all = "kebab-case")]
pub(crate) enum NetworkMode {
    Shared,
    #[schemars(skip)]
    Host,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct RouteConfig {
    #[schemars(regex(pattern = r"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$"))]
    pub(crate) name: String,
    pub(crate) from: String,
    pub(crate) to: String,
    pub(crate) via: String,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct PolicyConfig {
    #[schemars(regex(pattern = r"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$"))]
    pub(crate) name: String,
    pub(crate) network: String,
    /// Optional router VM (config key) that must apply this policy when multiple
    /// routers attach to `network`. Same semantics as `routes.*.via`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) via: Option<String>,
    pub(crate) forward: ForwardPolicy,
    #[serde(default)]
    pub(crate) allow: Vec<AllowRule>,
}

#[derive(Clone, Copy, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(rename_all = "kebab-case")]
pub(crate) enum ForwardPolicy {
    DenyAll,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct AllowRule {
    pub(crate) to: String,
    pub(crate) proto: Protocol,
    #[serde(default)]
    pub(crate) ports: Vec<u16>,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Protocol {
    Tcp,
    Udp,
    Icmp,
}

/// Declarative journald units surfaced in UI/CLI log navigation (`logs.journald`).
#[derive(Clone, Debug, Default, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct VmLogsConfig {
    #[serde(default)]
    pub(crate) journald: Vec<String>,
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
#[schemars(transform = vm_disk_alias_schema)]
pub(crate) struct VmConfig {
    pub(crate) from: String,
    /// Mac that runs this VM; required with `spec.hosts`, one of its names.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) host: Option<String>,
    #[serde(default = "default_clone")]
    pub(crate) clone: CloneMode,
    #[serde(alias = "dataDisk")]
    #[schemars(regex(pattern = r"^[1-9][0-9]*[GTgt][Ii]?[Bb]?$"))]
    pub(crate) disk: String,
    #[serde(default)]
    #[schemars(range(min = 1))]
    pub(crate) cpus: Option<u32>,
    #[serde(default)]
    #[schemars(regex(pattern = r"^[1-9][0-9]*(?:[KMGTP]i?B?|[kmgpt]i?b?)?$"))]
    pub(crate) memory: Option<String>,
    /// Attach a Virtio display, keyboard and pointing device at boot.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(crate) graphics: bool,
    #[schemars(length(min = 1))]
    pub(crate) networks: Vec<VmNetwork>,
    #[serde(default, rename = "cloudInit")]
    pub(crate) cloud_init: Option<String>,
    #[serde(default, rename = "dependsOn")]
    pub(crate) depends_on: Vec<String>,
    #[serde(default)]
    pub(crate) roles: Vec<String>,
    #[serde(default)]
    pub(crate) requires: Vec<String>,
    /// VM-level host port forwards, e.g. `"8080:80"` or `"127.0.0.1:8080:80"`.
    #[serde(default)]
    pub(crate) ports: Vec<String>,
    /// virtiofs mounts; `source` references `spec.volumes` name.
    #[serde(default)]
    pub(crate) mounts: Vec<VmMount>,
    /// Docker Compose files relative to the stack config (docker-role VMs only).
    #[serde(default, rename = "composeFiles")]
    pub(crate) compose_files: Vec<ComposeFile>,
    /// Declarative default containers (docker-role VMs only); key = container name.
    #[serde(default)]
    pub(crate) containers: BTreeMap<String, ContainerConfig>,
    /// Optional log sources (journald units for navigation and `vm logs --list-sources`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) logs: Option<VmLogsConfig>,
}

// Schemars omits serde field aliases. Keep both v1 spellings subject to the
// same size constraint and reject duplicates, as the typed decoder does.
fn vm_disk_alias_schema(schema: &mut Schema) {
    let properties = schema
        .get_mut("properties")
        .and_then(Value::as_object_mut)
        .expect("VmConfig has schema properties");
    let mut legacy_disk = properties["disk"].clone();
    legacy_disk["deprecated"] = json!(true);
    properties.insert("dataDisk".into(), legacy_disk);
    schema
        .get_mut("required")
        .and_then(Value::as_array_mut)
        .expect("VmConfig has required fields")
        .retain(|field| field != "disk");
    schema.insert(
        "oneOf".into(),
        json!([{ "required": ["disk"] }, { "required": ["dataDisk"] }]),
    );
}

/// Declared host→guest virtiofs mount (`source` = volume name).
#[derive(Clone, Debug, Deserialize, Eq, JsonSchema, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct VmMount {
    pub(crate) source: String,
    pub(crate) target: String,
    #[serde(default, rename = "readOnly")]
    pub(crate) read_only: bool,
}

/// Parsed host→guest TCP port forward (Alpha: bind loopback only).
#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct PortForward {
    pub(crate) bind: String,
    pub(crate) host_port: u16,
    pub(crate) vm: String,
    pub(crate) guest_port: u16,
    pub(crate) source: String,
}

/// VirtioFS MultipleDirectoryShare device tag (reserved; not a volume name).
pub(crate) const VIRTIOFS_DEVICE_TAG: &str = "vzctl";

#[derive(Clone, Copy, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum CloneMode {
    Linked,
}

fn default_clone() -> CloneMode {
    CloneMode::Linked
}

#[derive(Clone, Debug, Deserialize, JsonSchema, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct VmNetwork {
    pub(crate) name: String,
    pub(crate) ip: String,
}

/// The exported schema plus retired spellings of configs that exist already.
pub(super) fn readable_schema() -> Value {
    let mut schema = json_schema();
    schema
        .pointer_mut("/definitions/NetworkMode/enum")
        .and_then(Value::as_array_mut)
        .expect("network mode is an enum")
        .push(json!("host"));
    // Older writers accepted sizes that VM creation cannot use. Keep the
    // stack readable for repairs and down; unsupported_settings checks these.
    for key in ["disk", "dataDisk"] {
        schema["definitions"]["VmConfig"]["properties"][key]["pattern"] =
            json!(r"^[1-9][0-9]*[KMGTPkmgtp][Ii]?[Bb]?$");
    }
    schema
}

pub(crate) fn json_schema() -> Value {
    let generator = SchemaSettings::draft07().into_generator();
    let mut schema = serde_json::to_value(generator.into_root_schema_for::<Environment>())
        .expect("hypernetwork schema always serializes");
    if let Some(object) = schema.as_object_mut() {
        object.insert(
            "$id".to_string(),
            json!("https://vzctl.dev/schemas/hypernetwork-v1.schema.json"),
        );
        object.insert(
            "title".to_string(),
            json!("vzctl hypernetwork/v1 Environment"),
        );
    }
    // schemars ignores serde aliases when generating enum variants.
    // Validation and exported schemas must accept the same migration spelling.
    if let Some(values) = schema
        .pointer_mut("/definitions/ProbeExpect/enum")
        .and_then(Value::as_array_mut)
    {
        values.push(json!("http_2xx"));
    }
    schema
}
