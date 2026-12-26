use super::*;

impl PlanAction {
    /// A confirmed VM change; hardware changes may still keep the bundle.
    pub(super) fn replaces_vm(&self) -> bool {
        self.changes_vm() && self.breaking
    }

    /// Any change of an existing VM, including those that keep it.
    pub(super) fn changes_vm(&self) -> bool {
        self.kind == "vm" && matches!(self.action, "update" | "recreate")
    }

    pub(super) fn deletes_vm(&self) -> bool {
        self.kind == "vm" && self.action == "delete"
    }
}

/// Refuses settings no run can put into effect; `down` must work regardless.
pub(super) fn require_supported(environment: &Environment, mode: Mode) -> Result<(), Failure> {
    let issues = config::unsupported_settings(environment);
    if issues.is_empty() || matches!(mode, Mode::Down | Mode::Adopt) {
        return Ok(());
    }
    Err(invalid_config(&issues))
}

pub(super) fn load_config(path: &Path) -> Result<Environment, Failure> {
    load_config_with_revision(path).map(|(environment, _)| environment)
}

/// Use the same bytes for validation and the revision shown in a purge plan.
pub(super) fn load_config_with_revision(path: &Path) -> Result<(Environment, String), Failure> {
    let path = config::config_path(path);
    let source = fs::read_to_string(&path).map_err(|error| {
        Failure::new(
            EXIT_INVALID_INPUT,
            format!("cannot read {}: {error}", path.display()),
        )
    })?;
    let stack = config::validate_source_with_base(&source, path.parent())
        .map_err(|issues| invalid_config(&issues))?;
    Ok((stack, hex::encode(Sha256::digest(source.as_bytes()))))
}

fn invalid_config(issues: &[config::ValidationIssue]) -> Failure {
    let issues = issues
        .iter()
        .map(|issue| format!("{}: {}", issue.path, issue.message))
        .collect::<Vec<_>>();
    Failure::new(EXIT_INVALID_INPUT, issues.join("; "))
}

pub(super) fn desired_resources(environment: &Environment) -> Result<Vec<Resource>, Failure> {
    let mut resources = Vec::new();
    let project = environment.spec.project.clone();
    let stack = stack_id(environment);
    let mut add = |kind: &str, name: &str, spec: Value, state: &str| -> Result<(), Failure> {
        let spec = serde_json::to_string(&spec).map_err(|error| {
            Failure::new(EXIT_OPERATION, format!("serialize desired state: {error}"))
        })?;
        resources.push(Resource {
            kind: kind.to_string(),
            name: name.to_string(),
            labels: BTreeMap::from([
                ("managed-by".to_string(), "vzctl".to_string()),
                ("project".to_string(), project.clone()),
                ("stack_id".to_string(), stack.clone()),
                ("spec".to_string(), spec),
            ]),
            state: state.to_string(),
        });
        Ok(())
    };
    add(
        "dns",
        &environment.spec.domain,
        json!(environment.spec.dns),
        "active",
    )?;
    for (name, image) in &environment.spec.images {
        let state = if image.tag.is_some() {
            "sealed"
        } else {
            "pulled"
        };
        add("image", name, json!(image), state)?;
    }
    for (name, network) in &environment.spec.networks {
        // `span` changes nothing about the local vmnet, so it must not look
        // like a change that recreates it.
        let mut spec = json!(network);
        if let Some(spec) = spec.as_object_mut() {
            spec.remove("span");
        }
        add("network", name, spec, "active")?;
    }
    for (name, vm) in &environment.spec.vms {
        add(
            "vm",
            &vm_runtime_id(environment, name),
            vm_core_spec(vm),
            "running",
        )?;
        for (kind, workload, spec) in vm_workloads(name, vm) {
            add(kind, &workload, spec, "running")?;
        }
    }
    for route in &environment.spec.routes {
        add("route", &route.name, json!(route), "active")?;
    }
    for policy in &environment.spec.policies {
        add("policy", &policy.name, json!(policy), "active")?;
    }
    add(
        "resilience",
        "default",
        json!(environment.spec.resilience),
        "active",
    )?;
    add(
        "observability",
        "default",
        json!(environment.spec.observability),
        "active",
    )?;
    for port in &environment.spec.ports {
        add("port", port, json!(port), "active")?;
    }
    for (name, path) in &environment.spec.volumes {
        add("volume", name, json!(path), "active")?;
    }
    if let Some(certs) = &environment.spec.certs {
        add("certs", "default", json!(certs), "active")?;
    }
    if let Some(ingress) = &environment.spec.ingress {
        add("ingress", "default", json!(ingress), "active")?;
    }
    if let Some(oidc) = &environment.spec.oidc {
        add("oidc", "default", json!(oidc), "active")?;
    }
    for (name, cluster) in &environment.spec.kubernetes.clusters {
        add("kubernetes", name, json!(cluster), "ready")?;
    }
    for (name, provider) in &environment.spec.service_providers {
        add("service_provider", name, json!(provider), "configured")?;
    }
    for (name, claim) in &environment.spec.service_claims {
        add("service_claim", name, json!(claim), "ready")?;
    }
    for vm in environment.spec.vms.keys() {
        for (container, claims) in
            crate::docker::binding_consumers(vm, &environment.spec.service_claims)
        {
            add(
                "container_binding",
                &format!("{vm}/{container}"),
                json!({"claims":claims}),
                "mounted",
            )?;
        }
    }
    resources.sort_by(|left, right| (&left.kind, &left.name).cmp(&(&right.kind, &right.name)));
    Ok(resources)
}

pub(super) fn actual_resources(state: &Value) -> Result<Vec<Resource>, Failure> {
    serde_json::from_value(state["resources"].clone())
        .map_err(|error| Failure::new(EXIT_SUPERVISOR, format!("invalid stack state: {error}")))
}

pub(super) fn journal_context(state: &Value) -> Result<(Mode, bool), Failure> {
    let payload = state["journal"]["payload"].as_str().ok_or_else(|| {
        Failure::new(EXIT_INCOMPLETE_JOURNAL, "incomplete journal has no payload")
    })?;
    let payload: Value = serde_json::from_str(payload).map_err(|error| {
        Failure::new(
            EXIT_INCOMPLETE_JOURNAL,
            format!("invalid journal payload: {error}"),
        )
    })?;
    let mode = match payload["mode"].as_str() {
        Some("up") => Mode::Up,
        Some("apply") => Mode::Apply,
        Some("down") => Mode::Down,
        Some(other) => {
            return Err(Failure::new(
                EXIT_INCOMPLETE_JOURNAL,
                format!("cannot resume journal mode {other}"),
            ))
        }
        None => {
            return Err(Failure::new(
                EXIT_INCOMPLETE_JOURNAL,
                "incomplete journal has no mode",
            ))
        }
    };
    Ok((mode, payload["purge"].as_bool().unwrap_or(false)))
}

pub(super) fn build_plan(mode: Mode, desired: Vec<Resource>, actual: Vec<Resource>) -> Plan {
    let actual = with_legacy_workloads(actual);
    let moves = Moves::between(&desired, &actual);
    let desired_map = desired
        .iter()
        .map(|resource| ((resource.kind.clone(), resource.name.clone()), resource))
        .collect::<BTreeMap<_, _>>();
    let actual_map = actual
        .iter()
        .map(|resource| ((resource.kind.clone(), resource.name.clone()), resource))
        .collect::<BTreeMap<_, _>>();
    // `up` and `down` leave changed resources as they are.
    let updates = !matches!(mode, Mode::Up | Mode::Down);
    let mut actions = Vec::new();
    if mode != Mode::Down {
        actions.extend(moves.actions());
    }
    for (key, wanted) in &desired_map {
        if moves.covers(wanted) {
            continue;
        }
        match actual_map.get(key) {
            None => {
                let recreate = wanted.kind == "container_binding"
                    && binding_consumer_may_exist(wanted, &actual);
                actions.push(PlanAction {
                    action: if recreate { "recreate" } else { "create" },
                    kind: wanted.kind.clone(),
                    name: wanted.name.clone(),
                    breaking: recreate,
                    reason: if recreate {
                        "managed binding mount required; existing consumer containers are recreated"
                    } else {
                        "missing from actual state"
                    }
                    .to_string(),
                });
            }
            Some(current) => {
                let change = spec_change(current, wanted);
                let replaced = if wanted.kind == "vm" {
                    changed_creation_fields(current, wanted, &actual, &desired)
                } else {
                    Vec::new()
                };
                if !replaced.is_empty() && updates {
                    actions.push(PlanAction {
                        action: "recreate",
                        kind: wanted.kind.clone(),
                        name: wanted.name.clone(),
                        breaking: true,
                        reason: replacement_reason(&replaced),
                    });
                } else if change != SpecChange::Unchanged && updates {
                    actions.push(PlanAction {
                        action: if wanted.kind == "container_binding" {
                            "recreate"
                        } else {
                            "update"
                        },
                        kind: wanted.kind.clone(),
                        name: wanted.name.clone(),
                        breaking: !matches!(change, SpecChange::InPlace(_))
                            && matches!(
                                wanted.kind.as_str(),
                                "network" | "container_binding" | "vm"
                            ),
                        reason: match change {
                            SpecChange::InPlace(reason) => reason,
                            _ => update_reason(&wanted.kind).to_string(),
                        },
                    });
                } else if wanted.kind == "vm" && current.state == "stopped" && mode != Mode::Down {
                    actions.push(PlanAction {
                        action: "start",
                        kind: wanted.kind.clone(),
                        name: wanted.name.clone(),
                        breaking: false,
                        reason: "VM is stopped".to_string(),
                    });
                }
            }
        }
    }
    if updates {
        for (key, current) in &actual_map {
            if !desired_map.contains_key(key) && !moves.covers(current) {
                actions.push(removal(current));
            }
        }
    }
    if mode == Mode::Down {
        for vm in desired.iter().filter(|resource| resource.kind == "vm") {
            actions.push(PlanAction {
                action: "stop",
                kind: "vm".to_string(),
                name: vm.name.clone(),
                breaking: false,
                reason: "down stops VMs in reverse dependency order".to_string(),
            });
        }
    }
    actions.sort_by(|left, right| {
        (&left.kind, &left.name, left.action).cmp(&(&right.kind, &right.name, right.action))
    });
    Plan {
        pins: None,
        actions,
        desired,
        actual,
    }
}

/// Resources to record after a successful run. `up` and a plain `down` delete
/// nothing and do not update everything, so what they leave behind keeps its
/// recorded entry and stays visible as drift.
pub(super) fn recorded_resources(
    mode: Mode,
    desired: &[Resource],
    actual: Vec<Resource>,
) -> Vec<Resource> {
    let mut recorded = desired.to_vec();
    if mode == Mode::Apply {
        return recorded;
    }
    if mode == Mode::Down {
        for vm in recorded.iter_mut().filter(|entry| entry.kind == "vm") {
            vm.state = "stopped".to_string();
        }
    }
    let actual = with_legacy_workloads(actual);
    // Moving a VM to another Mac and back is in effect after `up`, too.
    let moves = Moves::between(desired, &actual);
    for current in actual {
        if moves.covers(&current) {
            continue;
        }
        let entry = recorded
            .iter_mut()
            .find(|entry| entry.kind == current.kind && entry.name == current.name);
        match entry {
            Some(entry) if mode == Mode::Down || !up_applies_changes(entry) => {
                entry.labels = current.labels;
            }
            Some(_) => {}
            None => recorded.push(current),
        }
    }
    recorded
}

/// `up` keeps changed VMs and their cloud-init as they are and never withdraws
/// a disabled edge section.
fn up_applies_changes(resource: &Resource) -> bool {
    !matches!(resource.kind.as_str(), "vm" | "ingress" | "oidc") && !is_cloud_init_input(resource)
}

#[derive(Debug, Eq, PartialEq)]
pub(super) enum SpecChange {
    Unchanged,
    /// The VM and its disk stay; the text says when the change takes effect.
    InPlace(String),
    Other,
}

fn spec_change(current: &Resource, wanted: &Resource) -> SpecChange {
    let (current_spec, wanted_spec) = (current.labels.get("spec"), wanted.labels.get("spec"));
    if wanted.kind == "vm" {
        vm_core_change(current_spec, wanted_spec)
    } else if current_spec == wanted_spec
        || (wanted.kind == "network" && same_network(current, wanted))
    {
        SpecChange::Unchanged
    } else {
        SpecChange::Other
    }
}

/// Whether two network specs differ at most in `mode`, which never reached the
/// live network.
fn same_network(current: &Resource, wanted: &Resource) -> bool {
    let settings = |network: &Resource| {
        let mut spec: Value = serde_json::from_str(network.labels.get("spec")?).ok()?;
        spec.as_object_mut()?.remove("mode");
        Some(spec)
    };
    settings(current).is_some_and(|current| Some(current) == settings(wanted))
}

fn update_reason(kind: &str) -> &'static str {
    match kind {
        "container_binding" => "binding mounts changed; consumer container must be recreated",
        CONTAINER_KIND => "container config changed; apply recreates the container",
        REMOTE_VM_KIND => "VM runs on a different Mac than before",
        COMPOSE_KIND => "Compose entry changed; apply brings the project up again",
        _ => "desired spec differs from actual state",
    }
}

/// Workloads are removed as routinely as they are recreated on change, and an
/// `input` is only the fingerprint of a file the config no longer references.
/// A VM on another Mac is that Mac's business.
fn removal_is_routine(kind: &str) -> bool {
    is_workload(kind) || matches!(kind, "input" | REMOTE_VM_KIND)
}

/// Plan action for a resource that left the desired state.
fn removal(current: &Resource) -> PlanAction {
    let retained = matches!(
        current.kind.as_str(),
        "kubernetes" | "service_claim" | "service_provider"
    );
    let (action, reason) = match current.kind.as_str() {
        "kubernetes" => ("retain", "Kubernetes declaration removed; existing cluster and objects are retained (no implicit prune)"),
        "service_claim" | "service_provider" => ("retain", "service declaration removed; external service resources are retained"),
        "container_binding" => ("recreate", "binding mounts removed; consumer container must be recreated"),
        CONTAINER_KIND => ("delete", "container removed from config; apply removes it (volumes are kept)"),
        REMOTE_VM_KIND => ("delete", "VM on another Mac removed from config; nothing to do here"),
        COMPOSE_KIND => ("delete", "Compose entry removed from config; apply runs compose down (volumes are kept)"),
        _ => ("delete", "managed resource absent from desired state"),
    };
    PlanAction {
        action,
        kind: current.kind.clone(),
        name: current.name.clone(),
        breaking: !retained && !removal_is_routine(&current.kind),
        reason: reason.to_string(),
    }
}

/// VMs with their dependencies first.
pub(super) fn dependency_order(vms: &BTreeMap<String, VmConfig>) -> Result<Vec<String>, Failure> {
    fn visit(
        name: &str,
        vms: &BTreeMap<String, VmConfig>,
        visiting: &mut BTreeSet<String>,
        visited: &mut BTreeSet<String>,
        result: &mut Vec<String>,
    ) -> Result<(), Failure> {
        if visited.contains(name) {
            return Ok(());
        }
        if !visiting.insert(name.to_string()) {
            return Err(Failure::new(EXIT_INVALID_INPUT, "VM dependency cycle"));
        }
        let Some(vm) = vms.get(name) else {
            // Runs on another Mac: waiting for it could block forever.
            visiting.remove(name);
            return Ok(());
        };
        for dependency in &vm.depends_on {
            visit(dependency, vms, visiting, visited, result)?;
        }
        visiting.remove(name);
        visited.insert(name.to_string());
        result.push(name.to_string());
        Ok(())
    }
    let mut result = Vec::new();
    let mut visiting = BTreeSet::new();
    let mut visited = BTreeSet::new();
    for name in vms.keys() {
        visit(name, vms, &mut visiting, &mut visited, &mut result)?;
    }
    Ok(result)
}

pub(crate) fn stack_id(environment: &Environment) -> String {
    format!("{}:{}", environment.spec.project, environment.metadata.name)
}

pub(super) fn desired_hash(
    environment: &Environment,
    resources: &[Resource],
) -> Result<String, Failure> {
    // Hash the whole parsed document as well as file fingerprints. New config fields
    // are covered automatically, even before they gain a dedicated plan resource.
    let bytes = serde_json::to_vec(&(environment, resources))
        .map_err(|error| Failure::new(EXIT_OPERATION, format!("hash desired state: {error}")))?;
    Ok(hex::encode(Sha256::digest(bytes)))
}

pub(super) fn plan_output(stack_id: &str, plan: &Plan) -> Value {
    json!({
        "message": if plan.actions.is_empty() { "no changes" } else { "changes planned" },
        "stack_id": stack_id,
        "actions": plan.actions,
        "changed": !plan.actions.is_empty(),
        "breaking": plan.actions.iter().filter(|action| action.breaking).count(),
    })
}
