import SupervisorKit
import SwiftUI

struct ProjectOperationsView: View {
    let model: ProjectOperations
    let refreshID: Int
    @State private var confirmation: Confirmation?
    @State private var plan: StackPlan?
    @State private var planError: String?
    @State private var reading: PlanRead?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Projektbetrieb").font(.title2.bold())
                    Text(model.project.path).foregroundStyle(.secondary).textSelection(.enabled)
                }
                stackState
                Divider()
                ViewThatFits(in: .horizontal) {
                    HStack { actions }
                    VStack(alignment: .leading) { actions }
                }
                if let planError { warning(planError) }
                if let plan, let reading {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(reading.title) · \(plan.actions.count) " + (plan.actions.count == 1 ? "Änderung" : "Änderungen")).font(.headline)
                        ForEach(Array(plan.actions.enumerated()), id: \.offset) { _, action in
                            Text("\(action.action)  \(action.kind) / \(action.name)").font(.body.monospaced())
                            if action.breaking { Label("Destruktive Änderung", systemImage: "exclamationmark.triangle") }
                            if reading.details { Text(action.reason).foregroundStyle(.secondary) }
                        }
                    }
                }
                recovery
                if let operation = model.operation { jobSection(operation) }
                if let ingress = model.status?.ingress, ingress.enabled, !ingress.routes.isEmpty {
                    Divider()
                    ProjectIngressView(ingress: ingress)
                }
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: refreshID) {
            while !Task.isCancelled {
                await model.refreshStatus()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .task(id: reading) {
            guard reading != nil else { return }
            do {
                let fresh = try await model.readPlan()
                try Task.checkCancellation()
                plan = fresh
            } catch { if !Task.isCancelled { planError = error.localizedDescription } }
        }
        .sheet(item: $confirmation) { selected in
            ConfirmStackOperation(action: selected.action, project: model.project.name,
                                  journalID: selected.journalID,
                                  allowed: model.allows(selected.action) && model.status?.recovery?.journal?.id == selected.journalID) { force in
                model.submit(selected.action, journalID: selected.journalID, force: force)
                confirmation = nil
            }
        }
    }

    @ViewBuilder private var stackState: some View {
        if let message = model.statusError { warning(message) }
        if let status = model.status {
            let vmCount = status.inventory?.items.count
            let phase = status.inventory?.phase ?? "unknown"
            HStack {
                Label(status.phaseLabel, systemImage: phase == "down" ? "pause.circle" : "desktopcomputer")
                    .font(.headline)
                if let vmCount { Text("\(vmCount) VMs").foregroundStyle(.secondary) }
            }
            if let report = status.health, let health = report.summary.health {
                switch health {
                case "ok":
                    if report.summary.checks == "skipped" {
                        Text("Gastprüfungen pausiert").foregroundStyle(.secondary)
                    }
                case "degraded": warning("Dienstzustand eingeschränkt")
                case "critical": warning("Kritischer Dienstzustand")
                default: warning("Unbekannter Dienstzustand (\(health))")
                }
                ForEach(Array((report.warnings ?? []).enumerated()), id: \.offset) { _, item in warning(item.message) }
            } else {
                warning(status.health?.summary.message ?? status.healthError.flatMap { $0.isEmpty ? nil : $0 }
                        ?? "Dienstzustand unbekannt.")
            }
        } else if model.statusError == nil {
            ProgressView("Stackstatus wird geladen …")
        }
    }

    @ViewBuilder private var actions: some View {
        HStack {
            Button("Plan") { read(details: false) }.accessibilityIdentifier("stack.plan")
            Button("Diff") { read(details: true) }.accessibilityIdentifier("stack.diff")
        }
        HStack { actionButton(.up); actionButton(.apply); actionButton(.down) }
        actionButton(.purge)
    }

    private func read(details: Bool) {
        plan = nil
        planError = nil
        reading = PlanRead(details: details)
    }

    @ViewBuilder private var recovery: some View {
        if let snapshot = model.status {
            VStack(alignment: .leading, spacing: 6) {
                Text("Apply-Journal").font(.headline)
                if let state = snapshot.recovery {
                    if let lease = state.lease {
                        Label(lease.blocks(at: Date()) ? "Lease belegt" : "Lease abgelaufen", systemImage: "lock")
                        Text("\(lease.holder ?? "Inhaber unbekannt") · bis \(lease.expires_at ?? "unbekannt")")
                            .textSelection(.enabled)
                    }
                    if let journal = state.journal {
                        Text("Journal \(journal.id)").textSelection(.enabled)
                        Text([journal.mode, journal.status, journal.step].compactMap { $0 }.joined(separator: " · "))
                        if let reason = journal.error { warning(reason) }
                        HStack { actionButton(.resume); actionButton(.abort) }
                    } else { Text("Kein offener Vorgang").foregroundStyle(.secondary) }
                } else { warning("Journal und Lease konnten nicht ermittelt werden.") }
            }
        }
    }

    private func actionButton(_ action: StackOperation) -> some View {
        Button(action.label) { confirmation = Confirmation(action: action, journalID: model.status?.recovery?.journal?.id) }
            .disabled(!model.allows(action)).accessibilityIdentifier("stack." + action.rawValue)
    }

    private func jobSection(_ operation: StackOperation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text(operation.label).font(.headline)
            if let id = model.jobID {
                Text("Job-ID · " + id).font(.body.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("stack.job-id")
            }
            if let job = model.job {
                let label = switch job.status {
                case .queued: "In Warteschlange"
                case .running: "Läuft"
                case .succeeded: "Abgeschlossen"
                case .failed: "Fehlgeschlagen"
                }
                let lastKnown = model.operationError != nil && (job.status == .running || job.status == .queued)
                Text(lastKnown ? "Letzter bekannter Stand · " + label : label).accessibilityIdentifier("stack.job-status")
                if let progress = job.progress {
                    ProgressView(value: Double(progress.percent), total: 100) {
                        Text(progress.label ?? "Fortschritt")
                    } currentValueLabel: { Text("\(progress.percent) %") }
                }
                if !job.log.isEmpty {
                    Text("Fortschrittslog").font(.subheadline.bold())
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(job.log.enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }
            } else if model.busy { ProgressView("Auftrag wird geladen …").controlSize(.small) }
            if let message = model.operationError { warning(message) }
        }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle").textSelection(.enabled)
    }

    private struct PlanRead: Equatable {
        let id = UUID()
        let details: Bool
        var title: String { details ? "Diff" : "Plan" }
    }
    private struct Confirmation: Identifiable {
        let id = UUID()
        let action: StackOperation
        let journalID: String?
    }
}

private extension StackOperation {
    var label: String {
        switch self {
        case .up: "Up"
        case .apply: "Apply"
        case .down: "Down"
        case .purge: "Stack entfernen …"
        case .resume: "Journal fortsetzen"
        case .abort: "Journal abbrechen"
        }
    }

    var explanation: String {
        switch self {
        case .up: "Fehlende Ressourcen anlegen und gestoppte VMs starten."
        case .apply: "Den gewünschten Zustand aus hypernetwork.config.yaml anwenden."
        case .down: "Die VMs des Stacks geordnet herunterfahren. Ihre Daten bleiben erhalten."
        case .purge: "down --purge beendet die VMs sofort und löscht die verwalteten Ressourcen. VM-Daten gehen dabei verloren."
        case .resume: "Den unterbrochenen Vorgang mit dem gespeicherten Modus und seinen ursprünglichen Optionen fortsetzen."
        case .abort: "Das offene Journal verwerfen. Bereits ausgeführte Änderungen bleiben bestehen."
        }
    }
}

private struct ConfirmStackOperation: View {
    let action: StackOperation
    let project: String
    let journalID: String?
    let allowed: Bool
    let confirm: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var force = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(action.label + " · " + project).font(.title2.bold())
            Text(action.explanation)
            if let journalID { Text("Journal " + journalID).font(.callout.monospaced()) }
            if [.up, .apply, .resume].contains(action) {
                Toggle("Auch destruktive Änderungen zulassen (--force)", isOn: $force)
            }
            HStack {
                Spacer()
                Button("Abbrechen") { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("stack.confirm.cancel")
                Button(action == .purge ? "Endgültig entfernen" : action.label,
                       role: action == .purge || action == .abort || force ? .destructive : nil) { confirm(force) }
                    .disabled(!allowed).accessibilityIdentifier("stack.confirm.run")
            }
        }.padding(24).frame(width: 440)
    }
}

extension StackStatus {
    var phaseLabel: String {
        switch inventory?.phase {
        case "down": "Gestoppt"
        case "running": "Läuft"
        case "starting": "Startet"
        case "stopping": "Stoppt"
        case "reconciling": "Wird abgeglichen"
        case "partial": "Läuft teilweise"
        case "failed": "Fehlgeschlagen"
        default: "Stackzustand unbekannt"
        }
    }
}
