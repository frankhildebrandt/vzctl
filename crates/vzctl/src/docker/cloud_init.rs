//! Cloud-init for docker-role VMs and merging with user cloud-config.
use super::context::DOCKER_USER;
use serde_yaml::Value as YamlValue;
use std::fs;
use std::path::Path;

pub(crate) fn docker_role_cloud_config(
    pubkey: &str,
    include_engine: bool,
    docker_bip: Option<&str>,
) -> YamlValue {
    let mut map = serde_yaml::Mapping::new();
    let mut users = Vec::new();
    let mut user = serde_yaml::Mapping::new();
    user.insert(
        YamlValue::String("name".into()),
        YamlValue::String(DOCKER_USER.into()),
    );
    user.insert(
        YamlValue::String("groups".into()),
        YamlValue::Sequence(vec![
            YamlValue::String("sudo".into()),
            YamlValue::String("docker".into()),
        ]),
    );
    user.insert(
        YamlValue::String("shell".into()),
        YamlValue::String("/bin/bash".into()),
    );
    user.insert(
        YamlValue::String("sudo".into()),
        YamlValue::String("ALL=(ALL) NOPASSWD:ALL".into()),
    );
    user.insert(
        YamlValue::String("ssh_authorized_keys".into()),
        YamlValue::Sequence(vec![YamlValue::String(pubkey.into())]),
    );
    users.push(YamlValue::Mapping(user));
    map.insert(
        YamlValue::String("users".into()),
        YamlValue::Sequence(users),
    );

    // `vm exec` runs as vzctl-agent; docker.sock is root:docker mode 660.
    // Restart the agent so the long-lived process picks up supplementary groups.
    let agent_docker_group = YamlValue::Sequence(vec![
        YamlValue::String("sh".into()),
        YamlValue::String("-c".into()),
        YamlValue::String(
            "getent group docker >/dev/null && usermod -aG docker vzctl-agent \
             && (systemctl try-restart vzctl-agent || true) || true"
                .into(),
        ),
    ]);

    if include_engine {
        map.insert(
            YamlValue::String("package_update".into()),
            YamlValue::Bool(true),
        );
        map.insert(
            YamlValue::String("packages".into()),
            YamlValue::Sequence(vec![YamlValue::String("docker.io".into())]),
        );
        let bootcmd = vec![YamlValue::String(
            r#"(
  set -e
  if ! findmnt /var/lib/docker >/dev/null 2>&1; then
    ROOT_DISK=$(findmnt -n -o SOURCE / | sed 's/[0-9]*$//;s#^/dev/##')
    DEV=$(lsblk -ndo NAME,TYPE,RO,SIZE | awk -v root="$ROOT_DISK" '
      $2=="disk" && $3==0 && $1!=root { print $1, $4 }' | sort -k2 -h | tail -n1 | awk '{print $1}')
    if [ -n "$DEV" ] && [ -b "/dev/$DEV" ] && [ ! -b "/dev/${DEV}1" ]; then
      parted -s "/dev/$DEV" mklabel gpt mkpart primary ext4 1MiB 100%
      mkfs.ext4 -F "/dev/${DEV}1"
    fi
    if [ -n "$DEV" ] && [ -b "/dev/${DEV}1" ]; then
      mkdir -p /var/lib/docker
      grep -q ' /var/lib/docker ' /etc/fstab || \
        echo "/dev/${DEV}1 /var/lib/docker ext4 defaults,nofail 0 2" >> /etc/fstab
      mount /var/lib/docker || true
    fi
  fi
  mkdir -p /var/lib/docker/apt-cache /var/lib/docker/apt-lists
  printf 'Dir::Cache::Archives "/var/lib/docker/apt-cache";\n' > /etc/apt/apt.conf.d/00vzctl-cache
  printf 'Dir::State::Lists "/var/lib/docker/apt-lists";\n' > /etc/apt/apt.conf.d/00vzctl-lists
) || true
"#
            .into(),
        )];
        let mut runcmd = vec![
            YamlValue::Sequence(vec![
                YamlValue::String("systemctl".into()),
                YamlValue::String("enable".into()),
                YamlValue::String("--now".into()),
                YamlValue::String("docker".into()),
            ]),
            agent_docker_group.clone(),
        ];
        if docker_bip.is_some() {
            // daemon.json is written via write_files; restart after first boot packages.
            runcmd.push(YamlValue::Sequence(vec![
                YamlValue::String("systemctl".into()),
                YamlValue::String("restart".into()),
                YamlValue::String("docker".into()),
            ]));
        }
        map.insert(
            YamlValue::String("bootcmd".into()),
            YamlValue::Sequence(bootcmd),
        );
        map.insert(
            YamlValue::String("runcmd".into()),
            YamlValue::Sequence(runcmd),
        );
    } else {
        map.insert(
            YamlValue::String("runcmd".into()),
            YamlValue::Sequence(vec![agent_docker_group]),
        );
    }

    if let Some(bip) = docker_bip {
        map.insert(
            YamlValue::String("write_files".into()),
            YamlValue::Sequence(vec![docker_daemon_json_write_file(bip)]),
        );
    }

    YamlValue::Mapping(map)
}

fn docker_daemon_json_write_file(bip: &str) -> YamlValue {
    let content = format!("{{\n  \"bip\": \"{bip}\",\n  \"iptables\": false\n}}\n");
    let mut file = serde_yaml::Mapping::new();
    file.insert(
        YamlValue::String("path".into()),
        YamlValue::String("/etc/docker/daemon.json".into()),
    );
    file.insert(
        YamlValue::String("owner".into()),
        YamlValue::String("root:root".into()),
    );
    file.insert(
        YamlValue::String("permissions".into()),
        YamlValue::String("0644".into()),
    );
    file.insert(
        YamlValue::String("content".into()),
        YamlValue::String(content),
    );
    YamlValue::Mapping(file)
}

/// Ensure `/etc/docker/daemon.json` carries the hypernetwork docker bip.
pub(crate) fn ensure_docker_daemon_bip(mut config: YamlValue, bip: &str) -> YamlValue {
    let YamlValue::Mapping(ref mut map) = config else {
        return config;
    };
    let key = YamlValue::String("write_files".into());
    let mut files = match map.remove(&key) {
        Some(YamlValue::Sequence(items)) => items,
        _ => Vec::new(),
    };
    let path = "/etc/docker/daemon.json";
    files.retain(|item| {
        item.as_mapping()
            .and_then(|mapping| mapping.get(YamlValue::String("path".into())))
            .and_then(YamlValue::as_str)
            != Some(path)
    });
    files.push(docker_daemon_json_write_file(bip));
    map.insert(key, YamlValue::Sequence(files));
    config
}

/// Deep-merge cloud-config YAML. System scalars win; sequences are concatenated
/// (system first); mappings are recursively merged.
pub(crate) fn merge_cloud_config(system: YamlValue, user: Option<YamlValue>) -> YamlValue {
    let Some(user) = user else {
        return system;
    };
    merge_yaml(system, user)
}

fn merge_yaml(system: YamlValue, user: YamlValue) -> YamlValue {
    match (system, user) {
        (YamlValue::Mapping(mut system_map), YamlValue::Mapping(user_map)) => {
            for (key, user_value) in user_map {
                match system_map.remove(&key) {
                    Some(system_value) => {
                        system_map.insert(key, merge_yaml(system_value, user_value));
                    }
                    None => {
                        system_map.insert(key, user_value);
                    }
                }
            }
            YamlValue::Mapping(system_map)
        }
        (YamlValue::Sequence(mut system_seq), YamlValue::Sequence(user_seq)) => {
            system_seq.extend(user_seq);
            YamlValue::Sequence(system_seq)
        }
        (system_value, _) => system_value,
    }
}

pub(crate) fn load_user_cloud_init(path: &Path) -> Result<YamlValue, String> {
    let source = fs::read_to_string(path)
        .map_err(|error| format!("cannot read cloud-init {}: {error}", path.display()))?;
    let trimmed = source
        .strip_prefix("#cloud-config")
        .unwrap_or(&source)
        .trim_start_matches(['\n', '\r']);
    serde_yaml::from_str(trimmed)
        .map_err(|error| format!("invalid cloud-init YAML {}: {error}", path.display()))
}

pub(crate) fn render_user_data(config: &YamlValue) -> Result<String, String> {
    let body =
        serde_yaml::to_string(config).map_err(|error| format!("cloud-init render: {error}"))?;
    let body = body.strip_prefix("---\n").unwrap_or(&body).to_string();
    Ok(format!("#cloud-config\n{body}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn merge_appends_packages_and_keeps_system_hostname() {
        let system = serde_yaml::from_str::<YamlValue>(
            r#"
hostname: docker
users: [{name: vzctl}]
packages: [ca-certificates]
"#,
        )
        .unwrap();
        let user = serde_yaml::from_str::<YamlValue>(
            r#"
hostname: override
packages: [docker.io]
runcmd: [[systemctl, enable, --now, docker]]
"#,
        )
        .unwrap();
        let merged = merge_cloud_config(system, Some(user));
        let map = merged.as_mapping().unwrap();
        assert_eq!(
            map.get(YamlValue::String("hostname".into()))
                .and_then(YamlValue::as_str),
            Some("docker")
        );
        let packages = map
            .get(YamlValue::String("packages".into()))
            .and_then(YamlValue::as_sequence)
            .unwrap();
        assert_eq!(packages.len(), 2);
    }
}
