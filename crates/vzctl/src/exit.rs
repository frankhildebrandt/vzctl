//! Stable CLI exit codes — the single source of truth for
//! `docs/specs/cli-contract-v1.md` ("Stabile Exitcodes"). Codes are never
//! reused within v1; a test below keeps this table and the spec in sync.

/// `stack.status`: stack degraded.
pub(crate) const EXIT_DEGRADED: u8 = 1;
/// Usage error, unknown command/flag.
pub(crate) const EXIT_USAGE: u8 = 2;
/// `stack.status`: stack critical (shares code `2` with usage per contract).
pub(crate) const EXIT_CRITICAL: u8 = 2;
/// Invalid input or validation failure.
pub(crate) const EXIT_INVALID_INPUT: u8 = 3;
/// Incomplete apply journal; `--resume`/`--abort` required (ADR 0003).
pub(crate) const EXIT_INCOMPLETE_JOURNAL: u8 = 5;
/// Apply lease held by another holder (ADR 0003).
pub(crate) const EXIT_LEASE_HELD: u8 = 6;
/// Supervisor socket or health failure.
pub(crate) const EXIT_SUPERVISOR: u8 = 10;
/// macOS 26 host baseline not met / not determinable.
pub(crate) const EXIT_HOST_UNSUPPORTED: u8 = 11;
/// Command/backend not yet available or implemented.
pub(crate) const EXIT_UNAVAILABLE: u8 = 12;
/// Image customization failed (`image seal`).
pub(crate) const EXIT_IMAGE_CUSTOMIZE: u8 = 13;
/// Image invariant/preservation failed (`image seal`).
pub(crate) const EXIT_IMAGE_INVARIANT: u8 = 14;
/// Image marker or read-only state failed (`image seal`).
pub(crate) const EXIT_IMAGE_STATE: u8 = 15;
/// VM root/data disk preparation failed (`vm create`).
pub(crate) const EXIT_VM_DISK: u8 = 16;
/// Network operation failed.
pub(crate) const EXIT_NETWORK: u8 = 17;
/// Route/policy or guest-agent operation failed.
pub(crate) const EXIT_ROUTE: u8 = 18;
/// Guest-agent operation failed (same code as route/policy per contract).
pub(crate) const EXIT_GUEST: u8 = EXIT_ROUTE;
/// macOS resolver operation failed.
pub(crate) const EXIT_RESOLVER: u8 = 19;
/// DNS query failed.
pub(crate) const EXIT_DNS_QUERY: u8 = 20;
/// Image network/metadata failure.
pub(crate) const EXIT_IMAGE_NETWORK: u8 = 21;
/// Image checksum failure.
pub(crate) const EXIT_IMAGE_CHECKSUM: u8 = 22;
/// Image architecture unsupported.
pub(crate) const EXIT_IMAGE_ARCH: u8 = 23;
/// Reconciler or VM-lifecycle (runtime) operation failed.
pub(crate) const EXIT_OPERATION: u8 = 24;
/// Host-service lifecycle failed (`services start|stop|restart`).
pub(crate) const EXIT_SERVICES: u8 = 25;
/// Debug data source or prerequisite failed.
pub(crate) const EXIT_DEBUG: u8 = 26;
/// External volume missing or unusable, or a storage move failed.
pub(crate) const EXIT_STORAGE: u8 = 27;
/// `stack wait`: the overall deadline was reached.
pub(crate) const EXIT_TIMEOUT: u8 = 124;
/// `stack wait`: interrupted with Ctrl-C.
pub(crate) const EXIT_INTERRUPTED: u8 = 130;

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;

    const SPEC: &str = include_str!("../../../docs/specs/cli-contract-v1.md");

    /// Every non-zero code defined here, in contract order.
    const DEFINED: &[u8] = &[
        EXIT_DEGRADED,
        EXIT_USAGE,
        EXIT_CRITICAL,
        EXIT_INVALID_INPUT,
        EXIT_INCOMPLETE_JOURNAL,
        EXIT_LEASE_HELD,
        EXIT_SUPERVISOR,
        EXIT_HOST_UNSUPPORTED,
        EXIT_UNAVAILABLE,
        EXIT_IMAGE_CUSTOMIZE,
        EXIT_IMAGE_INVARIANT,
        EXIT_IMAGE_STATE,
        EXIT_VM_DISK,
        EXIT_NETWORK,
        EXIT_ROUTE,
        EXIT_GUEST,
        EXIT_RESOLVER,
        EXIT_DNS_QUERY,
        EXIT_IMAGE_NETWORK,
        EXIT_IMAGE_CHECKSUM,
        EXIT_IMAGE_ARCH,
        EXIT_OPERATION,
        EXIT_SERVICES,
        EXIT_DEBUG,
        EXIT_STORAGE,
        EXIT_TIMEOUT,
        EXIT_INTERRUPTED,
    ];

    fn spec_codes() -> BTreeSet<u8> {
        let table = SPEC
            .split("## Stabile Exitcodes")
            .nth(1)
            .expect("contract has an exit-code section");
        table
            .lines()
            .filter_map(|line| line.strip_prefix("| `"))
            .filter_map(|rest| rest.split('`').next())
            .filter_map(|code| code.parse::<u8>().ok())
            .collect()
    }

    #[test]
    fn exit_codes_match_cli_contract_table() {
        let mut spec = spec_codes();
        assert!(spec.remove(&0), "contract lists success code 0");
        let defined: BTreeSet<u8> = DEFINED.iter().copied().collect();
        assert_eq!(defined, spec);
    }
}
