//! Evaluate only requested checks. Never forward raw controller records, URLs,
//! bindings, guest output, or curl diagnostics to the readiness report.
use super::{Activity, Budget, Environment, Failure, Kind, Target};
use crate::config::{ObservabilityProbe, ProbeExpect};
use crate::controllers::{self, ClaimConfig, Consumer};
use crate::exit::{EXIT_GUEST, EXIT_SUPERVISOR};
use crate::observability::{self, PROBE_TIMEOUT};
use crate::supervisor_rpc::{self, CallOptions, Timeouts};
use serde::Serialize;
use serde_json::{json, Value};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

#[derive(Serialize)]
pub(super) struct Observation {
    pub(super) state: &'static str,
    pub(super) reason: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) vm: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) vm_state: Option<String>,
}

impl Observation {
    pub(super) fn new(state: &'static str, reason: impl Into<String>) -> Self {
        Self {
            state,
            reason: reason.into(),
            vm: None,
            vm_state: None,
        }
    }

    fn inactive(name: &str, activity: &Activity<'_>) -> Self {
        let state = activity.state(name);
        let mut result = if state == "stopped" {
            Self::new("Skipped", "vm_stopped")
        } else {
            Self::new("Unknown", "vm_not_running")
        };
        result.vm = Some(name.to_string());
        result.vm_state = Some(token(state).unwrap_or("unknown").to_string());
        result
    }

    pub(super) fn claim(record: &Value) -> Self {
        let mut conditions = record["conditions"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|condition| condition["type"] == "Ready");
        let ready = conditions.next();
        if conditions.next().is_some() {
            return Self::new("Unknown", "InvalidClaimStatus");
        }
        let reason = ready
            .and_then(|condition| condition["reason"].as_str())
            .and_then(token);
        let state = match record["state"].as_str() {
            Some("Ready") if ready.is_some_and(|condition| condition["status"] == "True") => {
                "Ready"
            }
            Some("Pending") => "Pending",
            Some("Reconciling") => "Reconciling",
            Some("Conflict") => "Conflict",
            Some("Degraded") => "Degraded",
            Some("Retained") => "Retained",
            _ => return Self::new("Unknown", "InvalidClaimStatus"),
        };
        Self::new(
            state,
            reason.unwrap_or(if state == "Ready" {
                "Reconciled"
            } else {
                "NotReady"
            }),
        )
    }

    pub(super) fn probe(expect: ProbeExpect, result: &Value) -> Self {
        if result["status"] == "skipped" {
            return Self::new("Skipped", "ProbeSkipped");
        }
        if !result["status"].is_null() || !result["ok"].is_boolean() {
            return Self::new("Unknown", "InvalidProbeStatus");
        }
        // A working fallback IP does not make a failed DNS leg healthy.
        if expect == ProbeExpect::Tcp && result["dns"]["ok"] != true && result["ip"]["ok"] == true {
            return Self::new("Failed", "DnsLegFailed");
        }
        let ok = result["ok"] == true;
        if ok
            && expect == ProbeExpect::Http2xx
            && !matches!(result["status_code"].as_u64(), Some(200..=299))
        {
            return Self::new("Unknown", "InvalidProbeStatus");
        }
        let reason = match expect {
            ProbeExpect::Http2xx => match result["status_code"].as_u64() {
                Some(status @ 100..=599) if !ok && (200..=299).contains(&status) => {
                    format!("Http{status}Incomplete")
                }
                Some(status @ 100..=599) => format!("Http{status}"),
                _ => match result["error_code"].as_str() {
                    Some("dns") => "DnsFailed",
                    Some("tls") => "TlsFailed",
                    Some("timeout") => "ProbeTimeout",
                    Some("connect") => "ConnectFailed",
                    _ => "HttpFailed",
                }
                .to_string(),
            },
            ProbeExpect::Tcp => if ok { "Connected" } else { "TcpFailed" }.to_string(),
            ProbeExpect::Dns => if ok { "Resolved" } else { "DnsFailed" }.to_string(),
        };
        Self::new(if ok { "Ready" } else { "Failed" }, reason)
    }
}

fn token(value: &str) -> Option<&str> {
    (!value.is_empty()
        && value.len() <= 64
        && value
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'_'))
    .then_some(value)
}

fn rpc(budget: &Budget, socket: &Path, method: &str, mut params: Value) -> Result<Value, Failure> {
    let remaining = budget.remaining()?;
    let guest = method == "vm.agent.network_probe";
    if guest {
        // The guest rejects anything below 100ms. Never request work beyond
        // the budget left after DNS resolution.
        if remaining < Duration::from_millis(100) {
            // No valid guest RPC fits. Preserve the last observation while
            // the waiting thread still handles the deadline and Ctrl-C.
            std::thread::sleep(remaining);
            budget.remaining()?;
        }
        params["timeout_ms"] = json!(remaining.min(PROBE_TIMEOUT).as_millis());
    }
    let limit = remaining.min(Duration::from_secs(if guest { 4 } else { 3 }));
    let options = CallOptions::new(Timeouts {
        read: limit,
        write: limit,
    })
    .bounded(8 * 1024 * 1024);
    supervisor_rpc::call_with(socket, method, params, options).map_err(|error| {
        if guest && error.remote().is_some() {
            Failure::new(EXIT_GUEST, "GuestUnavailable")
        } else {
            Failure::new(EXIT_SUPERVISOR, format!("supervisor {method} unavailable"))
        }
    })
}

pub(super) fn inventory(budget: &Budget, socket: &Path) -> Result<Value, Failure> {
    let socket = socket.to_owned();
    budget.blocking(move |budget| rpc(&budget, &socket, "vm.list", json!({})))
}

fn probe(
    budget: &Budget,
    environment: &Arc<Environment>,
    socket: &Path,
    probe: &ObservabilityProbe,
) -> Result<Observation, Failure> {
    let expect = probe.expect;
    if probe.from == "host" && expect == ProbeExpect::Http2xx {
        let timeout = budget.remaining()?.min(PROBE_TIMEOUT);
        let value =
            observability::host_http_probe(&probe.target, timeout, |command| budget.curl(command));
        return Ok(Observation::probe(expect, &value));
    }
    let environment = environment.clone();
    let socket = socket.to_owned();
    let probe = probe.clone();
    budget.blocking(move |budget| {
        let result = observability::probe_with(&environment, &probe, |params| {
            rpc(&budget, &socket, "vm.agent.network_probe", params)
        });
        match result {
            Ok(value) => Ok(Observation::probe(expect, &value)),
            Err(failure) if failure.code == EXIT_GUEST => {
                Ok(Observation::new("Failed", failure.message))
            }
            Err(failure) => Err(failure),
        }
    })
}

/// A controller record can outlive the VMs serving the claim and receiving
/// its bindings. Recheck these dependencies against each live inventory.
fn inactive_claim_vm<'a>(
    environment: &'a Environment,
    activity: &Activity<'_>,
    claim: &'a ClaimConfig,
) -> Option<&'a str> {
    let provider = controllers::provider(environment, claim)
        .ok()
        .and_then(|p| p.via.as_deref());
    let consumers = claim
        .consumers
        .iter()
        .filter_map(|consumer| match consumer {
            Consumer::Vm(target) => Some(target.vm.as_str()),
            Consumer::Container(target) => target.container.split_once('/').map(|(vm, _)| vm),
            Consumer::Kubernetes(target) => environment
                .spec
                .kubernetes
                .clusters
                .get(&target.kubernetes.cluster)
                .map(|config| config.server.as_str()),
        });
    provider
        .into_iter()
        .chain(claim.backend_vm(environment))
        .chain(consumers)
        .find(|vm| activity.state(vm) != "running")
}

pub(super) fn observe(
    budget: &Budget,
    environment: &Arc<Environment>,
    activity: &Activity<'_>,
    socket: &Path,
    target: &Target,
) -> Result<Observation, Failure> {
    match target.kind {
        Kind::Probe => {
            let selected = environment
                .spec
                .observability
                .probes
                .iter()
                .find(|probe| probe.name == target.name)
                .expect("selection validated");
            if let Some(vm) = activity.inactive_probe_vm(selected) {
                return Ok(Observation::inactive(&vm, activity));
            }
            probe(budget, environment, socket, selected)
        }
        Kind::Claim => {
            let claim = &environment.spec.service_claims[&target.name];
            if let Some(vm) = inactive_claim_vm(environment, activity, claim) {
                return Ok(Observation::inactive(vm, activity));
            }
            let environment = environment.clone();
            let name = target.name.clone();
            budget.blocking(move |_| {
                Ok(
                    match controllers::claim_status(&environment, &crate::state_dir(), &name) {
                        Ok(record) => Observation::claim(&record),
                        Err(error) => Observation::new("Unknown", error.code),
                    },
                )
            })
        }
    }
}
