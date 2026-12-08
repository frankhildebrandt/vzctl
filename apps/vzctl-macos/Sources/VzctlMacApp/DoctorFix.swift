import SupervisorKit

/// A host action that repairs one doctor check. `id` doubles as the
/// accessibility identifier of the title bar button.
struct DoctorFix: Identifiable {
    let id: String
    let label: String
    let symbol: String
    let action: HostAction

    /// The repair the supervisor's check details allow, if any.
    static func fix(for check: DoctorReport.Check, _ l: NativeLanguage) -> DoctorFix? {
        let details = check.details
        switch check.id {
        case "dns.bind_helper" where details?.requires_helper == true && check.status != "ok":
            return DoctorFix(id: "doctor.bind", label: l("Bind-Helper installieren", "Install bind helper"),
                             symbol: "network.badge.shield.half.filled", action: .installBindHelper)
        case "certs.host_trust" where details?.present == false:
            return DoctorFix(id: "doctor.ca.init", label: l("CA anlegen", "Initialize CA"),
                             symbol: "checkmark.seal", action: .initializeCA)
        case "certs.host_trust" where details?.present == true && details?.trusted == false:
            return DoctorFix(id: "doctor.ca.trust", label: l("CA vertrauen", "Trust CA"),
                             symbol: "lock.shield", action: .trustCA)
        case "supervisor.health" where details?.vz_edge_ok == false && details?.remediation?.edge?.action == "restart":
            return DoctorFix(id: "doctor.edge.restart", label: l("vz-edge neu starten", "Restart vz-edge"),
                             symbol: "arrow.clockwise.circle", action: .restartEdge)
        default:
            return nil
        }
    }
}
