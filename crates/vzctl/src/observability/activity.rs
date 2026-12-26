//! A clean stop is neutral. Failed/unknown helpers remain diagnostic failures.
use super::*;

pub(crate) struct Activity<'a> {
    environment: &'a Environment,
    runtime: &'a Value,
}

impl<'a> Activity<'a> {
    pub(crate) fn new(environment: &'a Environment, runtime: &'a Value) -> Self {
        Self {
            environment,
            runtime,
        }
    }

    pub(crate) fn state(&self, name: &str) -> &str {
        let id = format!("{}/{}", self.environment.spec.project, name);
        self.runtime
            .as_array()
            .into_iter()
            .flatten()
            .find(|record| record["vm_id"] == id)
            .map(|record| record["state"].as_str().unwrap_or("unknown"))
            // vm.list deliberately removes normally stopped helpers; unexpected
            // process exits retain a failed record in the Supervisor.
            .unwrap_or("stopped")
    }

    pub(super) fn stopped(&self, name: &str) -> bool {
        self.environment.spec.vms.contains_key(name) && self.state(name) == "stopped"
    }

    pub(super) fn all_stopped(&self) -> bool {
        !self.environment.spec.vms.is_empty()
            && self
                .environment
                .spec
                .vms
                .keys()
                .all(|name| self.stopped(name))
    }

    pub(super) fn network_needed(&self, network: &str) -> bool {
        self.environment.spec.vms.iter().any(|(name, vm)| {
            !self.stopped(name) && vm.networks.iter().any(|net| net.name == network)
        })
    }

    pub(super) fn ingress_dependency(&self, route: &crate::config::IngressRoute) -> Option<String> {
        Self::ingress_vm(route).filter(|name| self.stopped(name))
    }

    fn ingress_vm(route: &crate::config::IngressRoute) -> Option<String> {
        match crate::config::IngressUpstream::parse(&route.to) {
            Ok(crate::config::IngressUpstream::Vm { name, .. }) => Some(name),
            _ => None,
        }
    }

    pub(super) fn host_ingress_needed(&self) -> bool {
        self.environment
            .spec
            .ingress
            .as_ref()
            .is_some_and(|ingress| {
                ingress.enabled
                    && (self
                        .environment
                        .spec
                        .oidc
                        .as_ref()
                        .is_some_and(|oidc| oidc.enabled)
                        || ingress
                            .routes
                            .iter()
                            .any(|route| self.ingress_dependency(route).is_none()))
            })
    }

    pub(super) fn checks_skipped(&self) -> bool {
        self.all_stopped()
            && !self.host_ingress_needed()
            && self
                .environment
                .spec
                .observability
                .probes
                .iter()
                .all(|probe| self.probe_dependency(probe).is_some())
    }

    pub(super) fn probe_dependency(&self, probe: &ObservabilityProbe) -> Option<String> {
        self.blocked_by(probe, |name| self.stopped(name))
    }

    /// Readiness requires positive evidence for every VM the probe depends on.
    pub(crate) fn inactive_probe_vm(&self, probe: &ObservabilityProbe) -> Option<String> {
        self.blocked_by(probe, |name| self.state(name) != "running")
    }

    fn blocked_by(
        &self,
        probe: &ObservabilityProbe,
        blocked: impl Fn(&str) -> bool,
    ) -> Option<String> {
        if probe.from != "host" && blocked(&probe.from) {
            return Some(probe.from.clone());
        }
        let target = probe.target.as_str();
        let authority = target
            .split_once("://")
            .map_or(target, |(_, rest)| rest)
            .split(['/', '?', '#'])
            .next()
            .unwrap_or("");
        let host = authority
            .split(':')
            .next()
            .unwrap_or("")
            .trim_end_matches('.')
            .to_ascii_lowercase();
        let spec = &self.environment.spec;
        if let Some(ingress) = spec.ingress.as_ref().filter(|ingress| ingress.enabled) {
            let matches_host = |name: &str| {
                name.eq_ignore_ascii_case(&host)
                    || (ingress.host_aliases
                        && probe.from == "host"
                        && crate::ingress::short_localhost(name)
                            .is_some_and(|alias| alias.eq_ignore_ascii_case(&host)))
            };
            if let Some(route) = ingress.routes.iter().find(|r| matches_host(&r.host)) {
                return Self::ingress_vm(route).filter(|name| blocked(name));
            }
            if let Some(vm) = spec.service_claims.values().find_map(|claim| {
                claim
                    .host
                    .as_ref()
                    .filter(|h| matches_host(h))
                    .and_then(|_| claim.backend_vm(self.environment))
            }) {
                return blocked(vm).then(|| vm.to_string());
            }
        }
        spec.vms.iter().find_map(|(name, vm)| {
            let matches = vm.networks.iter().any(|net| {
                host == net.ip
                    || host.eq_ignore_ascii_case(&format!("{name}.{}.{}", net.name, spec.domain))
                    || host.eq_ignore_ascii_case(&format!(
                        "{name}.{}.{}.vz.test",
                        net.name, spec.project
                    ))
            });
            (matches && blocked(name)).then(|| name.clone())
        })
    }
}

pub(super) fn skipped(vm: Option<&str>) -> Value {
    json!({"status":"skipped", "reason":"vm_stopped", "vm":vm})
}

/// Only a complete, unambiguous inventory can establish absence as a clean stop.
pub(crate) fn validate_inventory(runtime: &Value) -> Result<(), (String, u8)> {
    let mut ids = std::collections::BTreeSet::new();
    if runtime.as_array().is_some_and(|records| {
        records.iter().all(|record| {
            record["vm_id"]
                .as_str()
                .is_some_and(|id| !id.is_empty() && ids.insert(id))
                && record["state"]
                    .as_str()
                    .is_some_and(|state| !state.is_empty())
        })
    }) {
        return Ok(());
    }
    Err((
        "VM inventory is malformed; stopped state cannot be determined".into(),
        EXIT_INVALID_INPUT,
    ))
}
