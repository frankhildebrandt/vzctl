//! Per-VM identity and cloud-init seed construction.

mod agent_payload;

use crate::vm_create::vm_id_basename;
use crate::*;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;

pub(crate) fn new_vm_identity(vm_id: &str, nic_count: usize) -> Result<VmIdentity, Failure> {
    let mut random = [0_u8; 32];
    File::open("/dev/urandom")
        .and_then(|mut file| std::io::Read::read_exact(&mut file, &mut random))
        .map_err(|error| {
            Failure::new(
                EXIT_VM_DISK,
                format!("cannot generate VM identity: {error}"),
            )
        })?;

    random[6] = (random[6] & 0x0f) | 0x40;
    random[8] = (random[8] & 0x3f) | 0x80;
    let instance_id = format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        random[0], random[1], random[2], random[3],
        random[4], random[5], random[6], random[7],
        random[8], random[9], random[10], random[11],
        random[12], random[13], random[14], random[15],
    );
    let count = nic_count.max(1);
    let mut mac_addresses = Vec::with_capacity(count);
    for index in 0..count {
        let offset = 17 + (index % 3) * 5;
        // Refresh entropy for additional NICs beyond the first buffer window.
        let mut bytes = [
            random[offset % 32],
            random[(offset + 1) % 32],
            random[(offset + 2) % 32],
            random[(offset + 3) % 32],
            random[(offset + 4) % 32],
        ];
        if index > 0 {
            File::open("/dev/urandom")
                .and_then(|mut file| std::io::Read::read_exact(&mut file, &mut bytes))
                .map_err(|error| {
                    Failure::new(EXIT_VM_DISK, format!("cannot generate NIC MAC: {error}"))
                })?;
        }
        mac_addresses.push(format!(
            "02:{:02x}:{:02x}:{:02x}:{:02x}:{:02x}",
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4]
        ));
    }
    let fqdn = cloud_init_fqdn(vm_id);
    let hostname = fqdn.split('.').next().unwrap_or("vm").to_string();
    Ok(VmIdentity {
        instance_id,
        hostname,
        fqdn,
        mac_addresses,
    })
}

pub(crate) fn cloud_init_fqdn(vm_id: &str) -> String {
    let normalized = vm_id_basename(vm_id)
        .to_ascii_lowercase()
        .replace('_', "-")
        .split('.')
        .filter(|label| !label.is_empty())
        .map(|label| label.trim_matches('-'))
        .filter(|label| !label.is_empty())
        .collect::<Vec<_>>()
        .join(".");
    if normalized.is_empty() {
        "vm".to_string()
    } else {
        normalized
    }
}

/// Inputs for one VM's NoCloud seed (`cidata.iso`).
pub(crate) struct CloudInitSeed<'a> {
    pub(crate) bundle_path: &'a Path,
    pub(crate) cidata_path: &'a Path,
    pub(crate) agent_token_path: &'a Path,
    pub(crate) identity: &'a VmIdentity,
    pub(crate) roles: &'a [String],
    pub(crate) networks: &'a [network::VmNetworkSelection],
    pub(crate) docker_bip: Option<&'a str>,
    pub(crate) root_password: Option<&'a str>,
    pub(crate) cloud_init: Option<&'a Path>,
    pub(crate) project: Option<&'a str>,
    /// Cached guest-utils bundle to ship on the seed for a first-boot agent
    /// install (unbaked upstream bases). `None` for baked images.
    pub(crate) agent_payload: Option<&'a Path>,
}

pub(crate) fn prepare_cloud_init_seed(
    backend: &dyn VmDiskBackend,
    seed: &CloudInitSeed<'_>,
) -> Result<CloudInitSummary, Failure> {
    let CloudInitSeed {
        bundle_path,
        cidata_path,
        agent_token_path,
        identity,
        roles,
        networks,
        docker_bip,
        root_password,
        cloud_init,
        project,
        agent_payload,
    } = *seed;
    let mut token_bytes = [0_u8; 32];
    File::open("/dev/urandom")
        .and_then(|mut file| std::io::Read::read_exact(&mut file, &mut token_bytes))
        .map_err(|error| {
            Failure::new(
                EXIT_VM_DISK,
                format!("cannot generate guest-agent token: {error}"),
            )
        })?;
    let token = URL_SAFE_NO_PAD.encode(token_bytes);
    write_private_file(agent_token_path, format!("{token}\n").as_bytes())?;

    let seed_directory = bundle_path.join(".cidata.seed");
    fs::create_dir(&seed_directory).map_err(|error| {
        Failure::new(
            EXIT_VM_DISK,
            format!(
                "cannot create cloud-init staging directory {}: {error}",
                seed_directory.display()
            ),
        )
    })?;
    fs::set_permissions(&seed_directory, fs::Permissions::from_mode(0o700)).map_err(|error| {
        Failure::new(
            EXIT_VM_DISK,
            format!(
                "cannot protect cloud-init staging directory {}: {error}",
                seed_directory.display()
            ),
        )
    })?;

    let meta_data = format!(
        "instance-id: {}\nlocal-hostname: {}\n",
        identity.instance_id, identity.hostname
    );
    let network_config = render_cloud_init_network_config(identity, networks);

    let mut system = json!({
        "preserve_hostname": false,
        "hostname": identity.hostname,
        "fqdn": identity.fqdn,
        "prefer_fqdn_over_hostname": true,
        "manage_etc_hosts": true,
        "ssh_deletekeys": true,
        "ssh_genkeytypes": ["ed25519", "rsa"],
        "growpart": { "mode": "auto", "devices": ["/"] },
        "resize_rootfs": true,
    });
    if let Some(password) = root_password {
        // F64: only a SHA-512-crypt hash lands in the seed (no plaintext at
        // rest) and SSH password auth is never enabled implicitly; opt in via
        // a user `--cloud-init` snippet with `ssh_pwauth: true`.
        let password = crate::sha_crypt::sha512_crypt(password).map_err(|error| {
            Failure::new(EXIT_VM_DISK, format!("cannot hash root password: {error}"))
        })?;
        system["disable_root"] = json!(false);
        system["chpasswd"] = json!({
            "expire": false,
            "users": [{ "name": "root", "password": password, "type": "hash" }],
        });
    }

    let mut write_files = vec![json!({
        "path": "/var/lib/vzctl/agent.token",
        "owner": "vzctl-agent:vzctl-agent",
        "permissions": "0600",
        "content": format!("{token}\n"),
    })];
    append_virtiofs_bind_files(&mut write_files);
    append_router_apply_files(&mut write_files);
    append_ca_inject_files(&mut write_files);
    let mut runcmd = Vec::new();
    append_agent_privilege_files(&mut write_files, &mut runcmd);
    if let Ok(ca_files) = crate::certs::nocloud_ca_write_files(&state_dir()) {
        write_files.extend(ca_files);
        append_ca_trust_update_command(&mut runcmd);
    }

    if roles.iter().any(|role| role == "router") {
        // Packages are installed before cloud-final runcmd. bootcmd protects
        // earlier starts; service guards also cover package-triggered Docker
        // startup before cloud-final has enabled forwarding.
        system["packages"] = json!(["nftables", "python3"]);
        system["bootcmd"] = json!([["sh", "-ec",
            "if command -v nft >/dev/null 2>&1; then nft list table inet vzctl >/dev/null 2>&1 || printf '%s\\n' 'table inet vzctl { chain forward { type filter hook forward priority 0; policy drop; }; }' | nft -f -; else sysctl -q -w net.ipv4.ip_forward=0; fi"
        ]]);
        for service in ["vzctl-agent", "docker"] {
            if service == "docker" && !roles.iter().any(|role| role == "docker") {
                continue;
            }
            write_files.push(root_file(
                &format!("/etc/systemd/system/{service}.service.d/20-vzctl-router-bootstrap.conf"),
                "0644",
                "# Managed by vzctl router-apply\n[Unit]\nAfter=systemd-sysctl.service nftables.service\n\n[Service]\nExecStartPre=+/usr/local/lib/vzctl/router-apply --bootstrap\n",
            ));
        }
        write_files.push(root_file(
            "/etc/sysctl.d/90-vzctl-router.conf",
            "0644",
            "net.ipv4.ip_forward=0\n",
        ));
        runcmd.insert(
            0,
            json!([
                "sh",
                "-ec",
                "sysctl --system && /usr/local/lib/vzctl/router-apply --bootstrap"
            ]),
        );
    }

    if agent_payload.is_some() {
        agent_payload::prepend_agent_bootcmd(&mut system);
    }
    system["write_files"] = json!(write_files);
    system["runcmd"] = json!(runcmd);
    let mut merged = serde_yaml::to_value(system)
        .map_err(|error| Failure::new(EXIT_VM_DISK, error.to_string()))?;
    let has_docker = roles.iter().any(|role| role == "docker");
    if has_docker {
        let project = project.unwrap_or("default");
        let (_, pubkey) = docker::ensure_ssh_keypair(&state_dir(), project)
            .map_err(|error| Failure::new(EXIT_VM_DISK, error))?;
        let include_engine = cloud_init.is_none();
        let docker_cfg = docker::docker_role_cloud_config(&pubkey, include_engine, docker_bip);
        merged = docker::merge_cloud_config(merged, Some(docker_cfg));
    }
    if let Some(path) = cloud_init {
        let user = docker::load_user_cloud_init(path)
            .map_err(|error| Failure::new(EXIT_VM_DISK, error))?;
        merged = docker::merge_cloud_config(merged, Some(user));
    }
    if let Some(bip) = docker_bip.filter(|_| has_docker) {
        // User cloud-init may omit daemon.json; ensure bip after merge.
        merged = docker::ensure_docker_daemon_bip(merged, bip);
    }
    let summary = summarize_cloud_init(&merged, roles, cloud_init.is_some());
    let user_data =
        docker::render_user_data(&merged).map_err(|error| Failure::new(EXIT_VM_DISK, error))?;
    write_cloud_init_iso(
        backend,
        &seed_directory,
        cidata_path,
        &meta_data,
        &network_config,
        &user_data,
        agent_payload,
    )?;
    Ok(summary)
}

pub(crate) fn summarize_cloud_init(
    merged: &serde_yaml::Value,
    roles: &[String],
    custom: bool,
) -> CloudInitSummary {
    let sequence = |key: &str| {
        merged
            .as_mapping()
            .and_then(|map| map.get(serde_yaml::Value::String(key.to_string())))
            .and_then(serde_yaml::Value::as_sequence)
    };
    let packages = sequence("packages")
        .into_iter()
        .flatten()
        .filter_map(serde_yaml::Value::as_str)
        .map(safe_cloud_init_label)
        .collect();
    let write_files = sequence("write_files")
        .into_iter()
        .flatten()
        .filter_map(serde_yaml::Value::as_mapping)
        .filter_map(|file| file.get(serde_yaml::Value::String("path".to_string())))
        .filter_map(serde_yaml::Value::as_str)
        .map(safe_cloud_init_label)
        .collect();
    let commands = sequence("bootcmd").map(Vec::len).unwrap_or(0)
        + sequence("runcmd").map(Vec::len).unwrap_or(0);
    let users = sequence("users").map(Vec::len).unwrap_or(0);
    CloudInitSummary {
        datasource: "nocloud",
        custom,
        roles: roles.to_vec(),
        packages,
        write_files,
        commands,
        users,
    }
}

pub(crate) fn safe_cloud_init_label(value: &str) -> String {
    let lower = value.to_ascii_lowercase();
    if [
        "password",
        "passwd",
        "token",
        "secret",
        "authorization",
        "private-key",
    ]
    .iter()
    .any(|needle| lower.contains(needle))
    {
        "[redacted]".to_string()
    } else {
        value.chars().take(160).collect()
    }
}

pub(crate) fn write_cloud_init_iso(
    backend: &dyn VmDiskBackend,
    seed_directory: &Path,
    cidata_path: &Path,
    meta_data: &str,
    network_config: &str,
    user_data: &str,
    agent_payload: Option<&Path>,
) -> Result<(), Failure> {
    let seed_result = (|| {
        if let Some(bundle_dir) = agent_payload {
            agent_payload::stage_agent_payload(seed_directory, bundle_dir)?;
        }
        write_private_file(&seed_directory.join("meta-data"), meta_data.as_bytes())?;
        write_private_file(
            &seed_directory.join("network-config"),
            network_config.as_bytes(),
        )?;
        write_private_file(&seed_directory.join("user-data"), user_data.as_bytes())?;
        backend
            .create_cloud_init_iso(seed_directory, cidata_path)
            .map_err(|error| {
                Failure::new(
                    EXIT_VM_DISK,
                    format!(
                        "cannot create NoCloud seed {}: {error}",
                        cidata_path.display()
                    ),
                )
            })?;
        fs::set_permissions(cidata_path, fs::Permissions::from_mode(0o600)).map_err(|error| {
            Failure::new(
                EXIT_VM_DISK,
                format!(
                    "cannot protect NoCloud seed {}: {error}",
                    cidata_path.display()
                ),
            )
        })
    })();
    let cleanup_result = fs::remove_dir_all(seed_directory);
    seed_result?;
    cleanup_result.map_err(|error| {
        Failure::new(
            EXIT_VM_DISK,
            format!(
                "cannot remove cloud-init staging directory {}: {error}",
                seed_directory.display()
            ),
        )
    })?;
    Ok(())
}

/// `write_files` entry owned by root.
fn root_file(path: &str, permissions: &str, content: &str) -> Value {
    json!({
        "path": path,
        "owner": "root:root",
        "permissions": permissions,
        "content": content,
    })
}

/// A bundled guest script plus the sudoers rule that lets the agent run it.
fn append_privileged_script(write_files: &mut Vec<Value>, name: &str, sudoers: &str, script: &str) {
    let path = format!("/usr/local/lib/vzctl/{name}");
    write_files.push(root_file(&path, "0755", script));
    write_files.push(root_file(
        &format!("/etc/sudoers.d/{sudoers}"),
        "0440",
        &format!("vzctl-agent ALL=(root) NOPASSWD: {path}\n"),
    ));
}

fn append_virtiofs_bind_files(write_files: &mut Vec<Value>) {
    let script = guest_utils::VIRTIOFS_BIND_SCRIPT;
    append_privileged_script(write_files, "virtiofs-bind", "vzctl-virtiofs", script);
}

fn append_router_apply_files(write_files: &mut Vec<Value>) {
    let script = guest_utils::ROUTER_APPLY_SCRIPT;
    append_privileged_script(write_files, "router-apply", "vzctl-router", script);
}

pub(crate) fn append_ca_inject_files(write_files: &mut Vec<Value>) {
    let script = guest_utils::CA_INJECT_SCRIPT;
    append_privileged_script(write_files, "ca-inject", "vzctl-ca", script);
}

pub(crate) fn append_ca_trust_update_command(runcmd: &mut Vec<Value>) {
    runcmd.push(json!([
        "sh",
        "-c",
        "/usr/sbin/update-ca-certificates && openssl verify -CAfile /etc/ssl/certs/ca-certificates.crt /usr/local/share/ca-certificates/vzctl-local.crt",
    ]));
}

/// Passwordless sudo for `vzctl-agent` plus a unit refresh so clones pick up
/// NoNewPrivileges=no without rebaking the sealed base.
///
/// systemd loads `vzctl-agent.service` before cloud-config `write_files` runs,
/// so the first start can still inherit the sealed unit's `no_new_privs`.
/// `daemon-reload` + `restart` in runcmd (cloud-final) restarts under the
/// rewritten unit; later boots already read the on-disk unit.
///
/// F66: the sudo rule is intentionally broad; see guest-agent-v1.md
/// "Privilege model".
fn append_agent_privilege_files(write_files: &mut Vec<Value>, runcmd: &mut Vec<Value>) {
    write_files.push(root_file(
        "/etc/sudoers.d/vzctl-agent",
        "0440",
        "vzctl-agent ALL=(ALL) NOPASSWD:ALL\n",
    ));
    write_files.push(root_file(
        "/etc/systemd/system/vzctl-agent.service",
        "0644",
        guest_utils::AGENT_SYSTEMD_UNIT,
    ));
    runcmd.push(json!(["systemctl", "daemon-reload"]));
    runcmd.push(json!(["systemctl", "restart", "vzctl-agent.service"]));
}

pub(crate) fn render_cloud_init_network_config(
    identity: &VmIdentity,
    networks: &[network::VmNetworkSelection],
) -> String {
    if networks.is_empty() {
        return format!(
            "version: 2\nethernets:\n  nic0:\n    match:\n      macaddress: \"{}\"\n    set-name: enp0s1\n    dhcp4: true\n    dhcp6: false\n",
            identity.mac_addresses[0]
        );
    }
    let mut body = String::from("version: 2\nethernets:\n");
    for (index, network) in networks.iter().enumerate() {
        let mac = identity
            .mac_addresses
            .get(index)
            .unwrap_or(&identity.mac_addresses[0]);
        let iface = format!("enp0s{}", index + 1);
        let search = network
            .project
            .as_ref()
            .map_or_else(String::new, |project| {
                format!("      search:\n        - {project}.vz.test\n")
            });
        // Only the primary NIC gets a default route; extra NICs stay link-local.
        let routes = if index == 0 {
            format!(
                "    routes:\n      - to: default\n        via: {}\n        on-link: true\n",
                network.gateway
            )
        } else {
            String::new()
        };
        let nameservers = if index == 0 {
            format!(
                "    nameservers:\n      addresses:\n        - {}\n{}",
                network.dns, search
            )
        } else {
            String::new()
        };
        body.push_str(&format!(
            "  nic{index}:\n    match:\n      macaddress: \"{mac}\"\n    set-name: {iface}\n    dhcp4: false\n    dhcp6: false\n    addresses:\n      - {}/{}\n{routes}{nameservers}",
            network.ip, network.prefix
        ));
    }
    body
}

pub(crate) fn ensure_root_disk_min_bytes(path: &Path, min_bytes: u64) -> Result<(), Failure> {
    let metadata = fs::metadata(path).map_err(|error| {
        Failure::new(
            EXIT_VM_DISK,
            format!("cannot stat root disk {}: {error}", path.display()),
        )
    })?;
    if metadata.len() >= min_bytes {
        return Ok(());
    }
    OpenOptions::new()
        .write(true)
        .open(path)
        .and_then(|file| file.set_len(min_bytes))
        .map_err(|error| {
            Failure::new(
                EXIT_VM_DISK,
                format!(
                    "cannot grow root disk {} to {min_bytes} bytes: {error}",
                    path.display()
                ),
            )
        })
}

pub(crate) fn write_private_file(path: &Path, contents: &[u8]) -> Result<(), Failure> {
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .map_err(|error| {
            Failure::new(
                EXIT_VM_DISK,
                format!("cannot create private file {}: {error}", path.display()),
            )
        })?;
    file.write_all(contents)
        .and_then(|_| file.sync_all())
        .map_err(|error| {
            Failure::new(
                EXIT_VM_DISK,
                format!("cannot write private file {}: {error}", path.display()),
            )
        })
}

pub(crate) fn emit_vm_create_failure(format: OutputFormat, failure: &Failure) {
    eprintln!("{}", failure.message);
    if format == OutputFormat::Json {
        println!(
            "{}",
            json!({
                "apiVersion": VM_CREATE_API_VERSION,
                "command": "vm.create",
                "status": "fail",
                "exit_code": failure.code,
                "summary": {
                    "message": failure.message,
                },
            })
        );
    }
}
