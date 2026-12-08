import SupervisorKit
import SwiftUI

/// State, sizes and housekeeping of the default Docker VM. A stopped VM is
/// a normal state; only a failed supervisor run shows as a warning.
struct DefaultDockerStatusPanel: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let status: DefaultDockerStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(l("Zustand", "State")) { Text(verbatim: stateText) }
            LabeledContent(l("Größe", "Size")) { Text(verbatim: status.resources.active.map(sizeText) ?? "—") }
            if let learned = status.resources.learned, learned != status.resources.active {
                LabeledContent(l("Beim nächsten Start", "At next start")) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: sizeText(learned))
                        ForEach(learned.reasons, id: \.self) { Text(verbatim: $0).font(.callout).foregroundStyle(palette.muted) }
                    }
                }
            }
            LabeledContent(l("Eingestellt", "Configured")) { Text(verbatim: sizeText(status.resources.configured)) }
            LabeledContent(l("Zuletzt benutzt", "Last used")) { Text(verbatim: relative(status.activity.lastUsed)) }
            LabeledContent("Idle-Stop") { Text(verbatim: idleStopText) }
            LabeledContent(l("Aufgeräumt", "Pruned")) { Text(verbatim: relative(status.maintenance.lastPrune)) }
            LabeledContent("Trim") { Text(verbatim: relative(status.maintenance.lastTrim)) }
            if let reclaimed = status.maintenance.lastRun?.reclaimed, reclaimed.dockerBytes + reclaimed.hostBytes > 0 {
                LabeledContent(l("Freigegeben", "Reclaimed")) {
                    Text(verbatim: reclaimed.dockerBytes.formatted(.byteCount(style: .file)) + " Docker · "
                         + reclaimed.hostBytes.formatted(.byteCount(style: .file)) + " Host")
                }
            }
            if let outcome = status.controller?.lastStatus, outcome.state == "Degraded" {
                Label(l("Letzte automatische Wartung fehlgeschlagen: \(outcome.reason ?? "?")",
                        "Last automatic maintenance failed: \(outcome.reason ?? "?")"),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(palette.warning)
            }
        }
        .labeledContentStyle(FactStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel()
    }

    private var stateText: String {
        let state = switch status.state {
        case "running": l("Läuft", "Running")
        case "stopped": l("Gestoppt", "Stopped")
        case "missing": l("Noch nicht angelegt", "Not created yet")
        case "starting": l("Startet", "Starting")
        case "stopping": l("Stoppt", "Stopping")
        default: status.state
        }
        let suffix = status.enabled ? "" : " · " + l("deaktiviert", "disabled")
        return status.vmId + " · " + state + suffix
    }

    private func sizeText(_ size: DefaultDockerStatus.Size) -> String {
        "\(size.cpus) vCPU · \(size.memory) · \(size.disk)"
    }

    private var idleStopText: String {
        if status.idleStop == "0" { return l("aus", "off") }
        if let at = Self.date(status.idleStopAt) {
            return l("frühestens \(at.formatted(date: .omitted, time: .shortened))",
                     "at the earliest \(at.formatted(date: .omitted, time: .shortened))")
        }
        return l("nach \(status.idleStop ?? "?") ohne Nutzung", "after \(status.idleStop ?? "?") unused")
    }

    private func relative(_ text: String?) -> String {
        Self.date(text)?.formatted(.relative(presentation: .named)) ?? "—"
    }

    /// RFC 3339 from the CLI, with or without fractional seconds.
    static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        return (try? Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }
}
