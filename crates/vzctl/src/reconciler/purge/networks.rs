use super::*;

/// Preserve the actual network keys (including legacy unqualified IDs). Never
/// expand a confirmed selection by listing all stack networks again on delete.
#[derive(Default)]
pub(super) struct Networks {
    networks: BTreeMap<String, Value>,
    attachments: Vec<Value>,
    ports: Vec<Value>,
}

fn records<'a>(snapshot: &'a Value, field: &str) -> Result<&'a [Value], Failure> {
    snapshot[field]
        .as_array()
        .map(Vec::as_slice)
        .ok_or_else(|| Failure::new(EXIT_SUPERVISOR, format!("invalid net.list {field}")))
}

fn name<'a>(record: &'a Value, key: &str, fallback: &str) -> Result<&'a str, Failure> {
    record
        .get(key)
        .unwrap_or(&record[fallback])
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| Failure::new(EXIT_SUPERVISOR, format!("invalid inventory field {key}")))
}

impl Networks {
    pub fn inspect(
        env: &Environment,
        actual: &[Resource],
        snapshot: &Value,
        vms: &BTreeMap<String, Bundle>,
        actions: &mut Vec<Value>,
    ) -> Result<Self, Failure> {
        let project = &env.spec.project;
        let stack = stack_id(env);
        let mut selected = Self::default();
        let declared = env
            .spec
            .networks
            .keys()
            .map(String::as_str)
            .chain(
                actual
                    .iter()
                    .filter(|r| r.kind == "network")
                    .map(|r| r.name.as_str()),
            )
            .collect::<BTreeSet<_>>();
        let mut absent = declared.clone();
        let mut known = BTreeSet::new();
        for network in records(snapshot, "networks")? {
            let id = name(network, "id", "name")?;
            let logical = name(network, "name", "id")?;
            if !known.insert(id) {
                return Err(Failure::new(EXIT_SUPERVISOR, "duplicate net.list identity"));
            }
            let ours = network["project"] == *project && network["stack"] == stack;
            if !ours && network["project"] != *project && !declared.contains(logical) {
                continue;
            }
            let owner = network["stack"]
                .as_str()
                .or(network["project"].as_str())
                .unwrap_or("global");
            let (action, reason) = if ours {
                absent.remove(logical);
                if network["labels"]["managed-by"] == "vzctl"
                    && vms::owner_matches(&network["labels"], project, &stack)
                {
                    selected.networks.insert(id.to_string(), network.clone());
                    (Delete, "release the managed stack network")
                } else {
                    (Unresolved, "network ownership labels cannot be verified")
                }
            } else {
                (Keep, "network belongs to another owner")
            };
            let mut item = row(action, "network", id, owner, reason);
            item["cidr"] = network["cidr"].clone();
            actions.push(item);
        }
        for logical in absent {
            actions.push(row(
                Keep,
                "network",
                logical,
                &stack,
                "no local managed network",
            ));
        }
        for attachment in records(snapshot, "attachments")? {
            let id = name(attachment, "vm_id", "vm_id")?;
            let network = name(attachment, "network_id", "network")?;
            let ours = attachment["project"] == *project && attachment["stack"] == stack;
            let bundle = vms.get(id);
            let attached = selected.networks.contains_key(network);
            if !ours && !attached && bundle.is_none() {
                continue;
            }
            let automatic = attachment["labels"]["vzctl.dev/default-attachment"] == "true"
                && attachment["project"].is_null()
                && attachment["stack"].is_null();
            let owner = attachment["stack"]
                .as_str()
                .or(attachment["project"].as_str())
                .unwrap_or("global");
            let valid_vm = id
                .split_once('/')
                .is_some_and(|(p, key)| p == project && crate::vm_create::valid_vm_id_segment(key));
            let scoped =
                ours && valid_vm && (attached || attachment["labels"]["managed-by"] == "vzctl");
            let (action, reason) = if vms::owner_matches(&attachment["labels"], project, &stack)
                && (scoped || (automatic && bundle.is_some() && !attached))
            {
                selected.attachments.push(attachment.clone());
                (Delete, "detach this stack's network adapter")
            } else {
                (
                    Unresolved,
                    "foreign or unowned attachment on a selected VM or network",
                )
            };
            let mut item = row(action, "attachment", network, owner, reason);
            item["vm_id"] = json!(id);
            if let Some(vm) = bundle {
                item["instance_id"] = json!(vm.instance);
            }
            actions.push(item);
        }
        Ok(selected)
    }

    pub fn deletions(&self) -> impl Iterator<Item = &Value> {
        self.networks
            .values()
            .chain(&self.attachments)
            .chain(&self.ports)
    }

    /// vm.purge also removes every forward by VM ID. Include even a
    /// conflicting forward from another stack so it can block the operation.
    pub fn inspect_ports(
        &mut self,
        env: &Environment,
        vms: &BTreeMap<String, Bundle>,
        socket: &Path,
        actions: &mut Vec<Value>,
    ) -> Result<(), Failure> {
        self.ports = ports(env, vms, socket)?;
        for port in &self.ports {
            let id = name(port, "vm_id", "vm_id")?;
            let owner = port["stack"].as_str().unwrap_or("unknown");
            let ours = port["project"] == env.spec.project && owner == stack_id(env);
            let (action, reason) = if ours {
                (Delete, "remove the stack port forward")
            } else {
                (Unresolved, "foreign port forward targets a selected VM")
            };
            let bind = name(port, "bind", "bind")?;
            let number = port["host_port"]
                .as_u64()
                .ok_or_else(|| Failure::new(EXIT_SUPERVISOR, "invalid port.list host_port"))?;
            let mut item = row(action, "port", &format!("{bind}:{number}"), owner, reason);
            item["vm_id"] = json!(id);
            if let Some(vm) = vms.get(id) {
                item["instance_id"] = json!(vm.instance);
            }
            actions.push(item);
        }
        Ok(())
    }

    pub fn verify_ports(
        &self,
        env: &Environment,
        vms: &BTreeMap<String, Bundle>,
        socket: &Path,
    ) -> Result<(), Failure> {
        if ports(env, vms, socket)?
            .iter()
            .any(|port| !self.ports.contains(port))
        {
            return Err(changed());
        }
        Ok(())
    }

    pub fn detach(&self, env: &Environment, socket: &Path) -> Result<(), Failure> {
        let snapshot = rpc(socket, "net.list", json!({}))?;
        self.verify_networks(&snapshot)?;
        let current = records(&snapshot, "attachments")?;
        if self.attachments.iter().any(|a| !current.contains(a)) {
            return Err(changed());
        }
        for attachment in &self.attachments {
            // vm.purge drops the automatic adapter.
            if attachment["project"].is_null() {
                continue;
            }
            rpc(
                socket,
                "net.detach",
                json!({
                    "vm_id": attachment["vm_id"],
                    "network": name(attachment, "network_id", "network")?,
                    "project": env.spec.project,
                }),
            )?;
        }
        Ok(())
    }

    pub fn verify_detached(
        &self,
        vms: &BTreeMap<String, Bundle>,
        socket: &Path,
    ) -> Result<(), Failure> {
        let snapshot = rpc(socket, "net.list", json!({}))?;
        self.verify_networks(&snapshot)?;
        for attachment in records(&snapshot, "attachments")? {
            let id = name(attachment, "vm_id", "vm_id")?;
            let net = name(attachment, "network_id", "network")?;
            if (vms.contains_key(id) || self.networks.contains_key(net))
                && !self.attachments.contains(attachment)
            {
                return Err(changed());
            }
        }
        Ok(())
    }

    fn verify_networks(&self, snapshot: &Value) -> Result<(), Failure> {
        let current = records(snapshot, "networks")?;
        if self.networks.values().any(|n| !current.contains(n)) {
            return Err(changed());
        }
        Ok(())
    }

    pub fn delete(&self, env: &Environment, socket: &Path) -> Result<(), Failure> {
        self.verify_networks(&rpc(socket, "net.list", json!({}))?)?;
        for id in self.networks.keys() {
            rpc(
                socket,
                "net.delete",
                json!({ "name": id, "project": env.spec.project }),
            )?;
        }
        Ok(())
    }
}

fn ports(
    env: &Environment,
    vms: &BTreeMap<String, Bundle>,
    socket: &Path,
) -> Result<Vec<Value>, Failure> {
    let response = rpc(socket, "port.list", json!({}))?;
    let entries = response["ports"]
        .as_array()
        .ok_or_else(|| Failure::new(EXIT_SUPERVISOR, "invalid port.list response"))?;
    let stack = stack_id(env);
    let mut selected = Vec::new();
    for port in entries {
        let id = name(port, "vm_id", "vm_id")?;
        if vms.contains_key(id) || (port["project"] == env.spec.project && port["stack"] == stack) {
            selected.push(port.clone());
        }
    }
    Ok(selected)
}
