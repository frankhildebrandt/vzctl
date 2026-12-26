//! Resolve a registry ID from the supervisor and pin the registration and
//! directory, not the mutable display name, openedAt or the YAML file inode.

use crate::api::ApiClient;
use crate::StoreError;
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::fs::{self, OpenOptions};
use std::io::Read;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StackTarget {
    pub stack_id: String,
    pub registration_id: String,
    pub path: String,
    pub project: String,
    /// Reconciler identity (`spec.project:metadata.name`), not the registry ID.
    pub apply_id: String,
    device: u64,
    inode: u64,
}

/// Request-local snapshot. Refresh VM membership on every request so ordinary
/// atomic config edits (adding/removing a VM) do not require a new token.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StackAccess {
    pub target: StackTarget,
    pub name: String,
    pub opened_at: String,
    pub vm_ids: BTreeSet<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Registration {
    id: String,
    registration_id: String,
    path: String,
    name: String,
    opened_at: String,
}

fn unavailable() -> StoreError {
    StoreError::Invalid("MCP stack target is missing, ambiguous or invalid".into())
}

fn valid_key(key: &str) -> bool {
    (1..=63).contains(&key.len())
        && key.bytes().enumerate().all(|(index, byte)| {
            byte.is_ascii_alphanumeric() || (index > 0 && b"._-".contains(&byte))
        })
}

impl StackAccess {
    pub fn resolve(api: &ApiClient, id: &str) -> Result<Self, StoreError> {
        if id.trim().is_empty() || id.starts_with('-') || id.contains(char::is_control) {
            return Err(unavailable());
        }
        let mut registry = api.diagnostic_json("/v1/stacks").map_err(|_| {
            StoreError::Io(std::io::Error::other(
                "cannot read supervisor stack registry",
            ))
        })?;
        let rows: Vec<Registration> =
            serde_json::from_value(registry.get_mut("stacks").ok_or_else(unavailable)?.take())
                .map_err(|_| unavailable())?;
        let mut matches = rows.iter().filter(|row| row.id == id);
        let row = matches.next().ok_or_else(unavailable)?;
        if matches.next().is_some() || row.registration_id.is_empty() {
            return Err(unavailable());
        }
        let stack = Self::read(row)?;
        // A second registration for this directory or runtime namespace would
        // make VM, Docker and event ownership ambiguous. Do not guess if the
        // other registration cannot be resolved.
        for other in rows.iter().filter(|other| other.id != id) {
            let other = Self::read(other)?;
            if other.target.registration_id == stack.target.registration_id
                || other.target.path == stack.target.path
                || other
                    .target
                    .project
                    .eq_ignore_ascii_case(&stack.target.project)
            {
                return Err(unavailable());
            }
        }
        Ok(stack)
    }

    fn read(row: &Registration) -> Result<Self, StoreError> {
        let path = Path::new(&row.path);
        if !path.is_absolute() {
            return Err(unavailable());
        }
        let path = path.canonicalize().map_err(|_| unavailable())?;
        let directory = fs::metadata(&path).map_err(|_| unavailable())?;
        let config = path.join("hypernetwork.config.yaml");
        // Check the opened file, so a link or FIFO swapped in during a
        // config update cannot redirect or block the authorization check.
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(config)
            .map_err(|_| unavailable())?;
        if !file.metadata().is_ok_and(|info| info.is_file()) {
            return Err(unavailable());
        }
        const MAX_CONFIG: u64 = 4 * 1024 * 1024;
        let mut bytes = Vec::new();
        file.take(MAX_CONFIG + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| unavailable())?;
        if bytes.len() as u64 > MAX_CONFIG {
            return Err(unavailable());
        }
        // Decode the YAML mapping, including quoted names and duplicate-key
        // detection. Never fall back to a directory basename or registry name.
        let yaml: serde_yaml::Value = serde_yaml::from_slice(&bytes).map_err(|_| unavailable())?;
        if yaml["apiVersion"] != "hypernetwork/v1" || yaml["kind"] != "Environment" {
            return Err(unavailable());
        }
        let spec = &yaml["spec"];
        let project = spec["project"].as_str().ok_or_else(unavailable)?;
        let name = yaml["metadata"]["name"].as_str().ok_or_else(unavailable)?;
        if !valid_key(project) || project.eq_ignore_ascii_case("default") || !valid_key(name) {
            return Err(unavailable());
        }
        let mut vm_ids = BTreeSet::new();
        for key in spec["vms"].as_mapping().ok_or_else(unavailable)?.keys() {
            let key = key
                .as_str()
                .filter(|v| valid_key(v))
                .ok_or_else(unavailable)?;
            vm_ids.insert(format!("{project}/{key}"));
        }
        Ok(Self {
            target: StackTarget {
                stack_id: row.id.clone(),
                registration_id: row.registration_id.clone(),
                path: path.to_str().ok_or_else(unavailable)?.to_owned(),
                project: project.to_owned(),
                apply_id: format!("{project}:{name}"),
                device: directory.dev(),
                inode: directory.ino(),
            },
            name: row.name.clone(),
            opened_at: row.opened_at.clone(),
            vm_ids,
        })
    }
}
