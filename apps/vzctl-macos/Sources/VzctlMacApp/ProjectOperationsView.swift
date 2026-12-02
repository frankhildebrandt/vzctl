import SupervisorKit
import SwiftUI

struct ProjectOperationsView: View {
    @Environment(\.language) private var l
    let model: ProjectOperations
    let refreshID: Int
    @State private var confirmation: Confirmation?
    @State private var plan: StackPlan?
    @State private var planError: NativeMessage?
    @State private var reading: PlanRead?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(l("Projektbetrieb", "Project operations")).font(.title2.bold())
                    Text(model.project.path).foregroundStyle(.secondary).textSelection(.enabled)
                }
                stackState
                Divider()
                ViewThatFits(in: .horizontal) {
                    HStack { actions }
                    VStack(alignment: .leading) { actions }
                }
                if let planError { warning(planError.text(l)) }
                if let plan, let reading {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(reading.title) · \(plan.actions.count) " + (plan.actions.count == 1 ? l("Änderung", "change") : l("Änderungen", "changes"))).font(.headline)
                        ForEach(Array(plan.actions.enumerated()), id: \.offset) { _, action in
                            Text("\(action.action)  \(action.kind) / \(action.name)").font(.body.monospaced())
                            if action.breaking { Label(l("Destruktive Änderung", "Destructive change"), systemImage: "exclamationmark.triangle") }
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
            } catch { if !Task.isCancelled { planError = NativeMessage(error) } }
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
        if let message = model.statusError { warning(message.text(l)) }
        if let status = model.status {
            let vmCount = status.inventory?.items.count
            let phase = status.inventory?.phase ?? "unknown"
            HStack {
                Label(status.phaseLabel(l), systemImage: phase == "down" ? "pause.circle" : "desktopcomputer")
                    .font(.headline)
                if let vmCount { Text("\(vmCount) VMs").foregroundStyle(.secondary) }
            }
            if let report = status.health, let health = report.summary.health {
                switch health {
                case "ok":
                    if report.summary.checks == "skipped" {
                        Text(l("Gastprüfungen pausiert", "Guest checks paused")).foregroundStyle(.secondary)
                    }
                case "degraded": warning(l("Dienstzustand eingeschränkt", "Degraded service health"))
                case "critical": warning(l("Kritischer Dienstzustand", "Critical service health"))
                default: warning(l("Unbekannter Dienstzustand (\(health))", "Unknown service health (\(health))"))
                }
                ForEach(Array((report.warnings ?? []).enumerated()), id: \.offset) { _, item in warning(item.message) }
            } else {
                warning(status.health?.summary.message ?? status.healthError.flatMap { $0.isEmpty ? nil : $0 }
                        ?? l("Dienstzustand unbekannt.", "Unknown service health."))
            }
        } else if model.statusError == nil {
            ProgressView(l("Stackstatus wird geladen …", "Loading stack status…"))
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
                Text(l("Apply-Journal", "Apply journal")).font(.headline)
                if let state = snapshot.recovery {
                    if let lease = state.lease {
                        Label(lease.blocks(at: Date()) ? l("Lease belegt", "Lease held") : l("Lease abgelaufen", "Lease expired"), systemImage: "lock")
                        let holder = lease.holder ?? l("Inhaber unbekannt", "Unknown holder")
                        let expiry = lease.expires_at ?? l("unbekannt", "unknown")
                        Text(l("\(holder) · bis \(expiry)", "\(holder) · until \(expiry)"))
                            .textSelection(.enabled)
                    }
                    if let journal = state.journal {
                        Text("Journal \(journal.id)").textSelection(.enabled)
                        Text([journal.mode, journal.status, journal.step].compactMap { $0 }.joined(separator: " · "))
                        if let reason = journal.error { warning(reason) }
                        HStack { actionButton(.resume); actionButton(.abort) }
                    } else { Text(l("Kein offener Vorgang", "No pending operation")).foregroundStyle(.secondary) }
                } else { warning(l("Journal und Lease konnten nicht ermittelt werden.", "Could not determine journal and lease status.")) }
            }
        }
    }

    private func actionButton(_ action: StackOperation) -> some View {
        Button(action.label(l)) { confirmation = Confirmation(action: action, journalID: model.status?.recovery?.journal?.id) }
            .disabled(!model.allows(action)).accessibilityIdentifier("stack." + action.rawValue)
    }

    private func jobSection(_ operation: StackOperation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text(operation.label(l)).font(.headline)
            if let id = model.jobID {
                Text(l("Job-ID · ", "Job ID · ") + id).font(.body.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("stack.job-id")
            }
            if let job = model.job {
                let label = switch job.status {
                case .queued: l("In Warteschlange", "Queued")
                case .running: l("Läuft", "Running")
                case .succeeded: l("Abgeschlossen", "Completed")
                case .failed: l("Fehlgeschlagen", "Failed")
                }
                let lastKnown = model.operationError != nil && (job.status == .running || job.status == .queued)
                Text(lastKnown ? l("Letzter bekannter Stand · ", "Last known status · ") + label : label).accessibilityIdentifier("stack.job-status")
                if let progress = job.progress {
                    ProgressView(value: Double(progress.percent), total: 100) {
                        Text(progress.label ?? l("Fortschritt", "Progress"))
                    } currentValueLabel: { Text("\(progress.percent) %") }
                }
                if !job.log.isEmpty {
                    Text(l("Fortschrittslog", "Progress log")).font(.subheadline.bold())
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(job.log.enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }
            } else if model.busy { ProgressView(l("Auftrag wird geladen …", "Loading job…")).controlSize(.small) }
            if let message = model.operationError { warning(message.text(l)) }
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
    func label(_ l: NativeLanguage) -> String {
        switch self {
        case .up: "Up"
        case .apply: "Apply"
        case .down: "Down"
        case .purge: l("Stack entfernen …", "Remove stack…")
        case .resume: l("Journal fortsetzen", "Resume journal")
        case .abort: l("Journal abbrechen", "Abort journal")
        }
    }

    func explanation(_ l: NativeLanguage) -> String {
        switch self {
        case .up: l("Fehlende Ressourcen anlegen und gestoppte VMs starten.", "Create missing resources and start stopped VMs.")
        case .apply: l("Den gewünschten Zustand aus hypernetwork.config.yaml anwenden.", "Apply the desired state from hypernetwork.config.yaml.")
        case .down: l("Die VMs des Stacks geordnet herunterfahren. Ihre Daten bleiben erhalten.", "Shut down the stack’s VMs gracefully and keep their data.")
        case .purge: l("down --purge beendet die VMs sofort und löscht die verwalteten Ressourcen. VM-Daten gehen dabei verloren.", "down --purge immediately stops the VMs and deletes managed resources, including VM data.")
        case .resume: l("Den unterbrochenen Vorgang mit dem gespeicherten Modus und seinen ursprünglichen Optionen fortsetzen.", "Resume the interrupted operation using its saved mode and original options.")
        case .abort: l("Das offene Journal verwerfen. Bereits ausgeführte Änderungen bleiben bestehen.", "Discard the open journal. Changes already applied will be kept.")
        }
    }
}

private struct ConfirmStackOperation: View {
    @Environment(\.language) private var l
    let action: StackOperation
    let project: String
    let journalID: String?
    let allowed: Bool
    let confirm: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var force = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(action.label(l) + " · " + project).font(.title2.bold())
            Text(action.explanation(l))
            if let journalID { Text("Journal " + journalID).font(.callout.monospaced()) }
            if [.up, .apply, .resume].contains(action) {
                Toggle(l("Auch destruktive Änderungen zulassen (--force)", "Allow destructive changes (--force)"), isOn: $force)
            }
            HStack {
                Spacer()
                Button(l("Abbrechen", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("stack.confirm.cancel")
                Button(action == .purge ? l("Endgültig entfernen", "Permanently remove") : action.label(l),
                       role: action == .purge || action == .abort || force ? .destructive : nil) { confirm(force) }
                    .disabled(!allowed).accessibilityIdentifier("stack.confirm.run")
            }
        }.padding(24).frame(width: 440)
    }
}

extension StackStatus {
    func phaseLabel(_ l: NativeLanguage) -> String {
        switch inventory?.phase {
        case "down": l("Gestoppt", "Stopped")
        case "running": l("Läuft", "Running")
        case "starting": l("Startet", "Starting")
        case "stopping": l("Stoppt", "Stopping")
        case "reconciling": l("Wird abgeglichen", "Reconciling")
        case "partial": l("Läuft teilweise", "Partially running")
        case "failed": l("Fehlgeschlagen", "Failed")
        default: l("Stackzustand unbekannt", "Stack state unknown")
        }
    }
}
