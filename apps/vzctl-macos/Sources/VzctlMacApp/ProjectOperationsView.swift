import SupervisorKit
import SwiftUI

struct ProjectOperationsView: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let model: ProjectOperations
    let refreshID: Int
    var planRequest: PlanRequest?
    var openVM: ((ProjectVM) -> Void)?
    var navigate: ((WorkspacePage) -> Void)?
    @State private var confirmation: Confirmation?
    @State private var plan: StackPlan?
    @State private var planError: NativeMessage?
    @State private var reading: PlanRead?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                projectTitle
                stackState
                nextStep
                actionBar
                if interrupted { recovery }
                if let operation = model.operation {
                    ProjectJobView(operation: operation.label(l), model: model)
                }
                if reading != nil, plan == nil, planError == nil {
                    ProgressView(l("Plan wird gelesen …", "Reading plan…")).controlSize(.small)
                }
                if let planError { warning(planError.text(l)) }
                if let plan, let reading { planPanel(plan, reading: reading) }
                if let status = model.status { resources(status) }
                if !interrupted { recovery }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(palette.canvas)
        .task(id: refreshID) {
            await model.watchStatus()
        }
        .onChange(of: planRequest, initial: true) { _, request in
            if let request { read(details: request.details) }
        }
        .onChange(of: model.busy) { _, busy in
            // A finished job makes the plan shown next to it obsolete.
            if busy { plan = nil; reading = nil; planError = nil }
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

    private var projectTitle: some View {
        HStack(alignment: .center, spacing: 13) {
            Image(systemName: "square.3.layers.3d")
                .font(.system(size: 35, weight: .medium))
                .foregroundStyle(palette.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: model.project.name)
                    .font(.largeTitle.bold()).foregroundStyle(palette.ink)
                    .accessibilityAddTraits(.isHeader)
                Label {
                    Text(verbatim: model.project.path)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                } icon: { Image(systemName: "folder") }
                .font(.callout).foregroundStyle(palette.muted)
            }
        }
    }

    @ViewBuilder private var stackState: some View {
        if let message = model.statusError { warning(message.text(l)) }
        if let status = model.status {
            let phase = status.inventory?.phase
            let tone = statusColor(phase, current: model.statusIsCurrent)
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { phaseSummary(status, tone: tone); Spacer(minLength: 0); healthPill(status) }
                    VStack(alignment: .leading, spacing: 10) { phaseSummary(status, tone: tone); healthPill(status) }
                }
                if status.health?.summary.health == nil {
                    warning(status.health?.summary.message ?? status.healthError.flatMap { $0.isEmpty ? nil : $0 }
                            ?? l("Dienstzustand unbekannt.", "Unknown service health."))
                }
                ForEach(Array((status.health?.warnings ?? []).enumerated()), id: \.offset) { _, item in
                    warning(item.displayMessage(l))
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(tone.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(tone.opacity(0.48)).allowsHitTesting(false) }
        } else if model.statusError == nil {
            ProgressView(l("Stackstatus wird geladen …", "Loading stack status…")).controlSize(.small)
        }
    }

    private func phaseSummary(_ status: StackStatus, tone: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: phaseSymbol(status.inventory?.phase))
                .font(.system(size: 27, weight: .medium)).foregroundStyle(tone).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Stack · " + status.phaseLabel(l)).font(.title3.bold())
                    .accessibilityIdentifier("stack.phase")
                if !model.statusIsCurrent { Text(l("Letzter bekannter Stand", "Last known status")).font(.caption) }
                if let vms = status.inventory?.items, !vms.isEmpty {
                    let running = vms.filter { $0.present && $0.state == "running" }.count
                    Text(l("\(running) von \(vms.count) VMs aktiv", "\(running) of \(vms.count) VMs running"))
                        .font(.callout).foregroundStyle(palette.muted)
                }
            }
        }
    }

    private func statusColor(_ phase: String?, current: Bool = true) -> Color {
        guard current else { return palette.muted }
        switch phase {
        case "running": return palette.positive
        case "partial": return palette.warning
        case "failed": return palette.danger
        case "starting", "stopping", "reconciling": return palette.accent
        default: return palette.muted
        }
    }

    private func phaseSymbol(_ phase: String?) -> String {
        switch phase {
        case "running": "square.3.layers.3d"
        case "down", "stopped": "pause.circle"
        case "starting", "stopping", "reconciling": "arrow.triangle.2.circlepath"
        case "partial", "failed": "exclamationmark.triangle"
        default: "questionmark.circle"
        }
    }

    @ViewBuilder private func healthPill(_ status: StackStatus) -> some View {
        if let report = status.health, let health = report.summary.health {
            switch health {
            case "ok" where report.summary.checks == "skipped":
                WorkspaceStatusPill(title: l("Gastprüfungen pausiert", "Guest checks paused"), symbol: "pause.circle", color: palette.muted)
            case "ok":
                WorkspaceStatusPill(title: l("Dienstzustand OK", "Service health OK"), symbol: "checkmark.circle", color: palette.positive)
            case "degraded":
                WorkspaceStatusPill(title: l("Dienstzustand eingeschränkt", "Degraded service health"), symbol: "exclamationmark.triangle", color: palette.warning)
            case "critical":
                WorkspaceStatusPill(title: l("Kritischer Dienstzustand", "Critical service health"), symbol: "exclamationmark.octagon", color: palette.danger)
            default:
                WorkspaceStatusPill(title: l("Unbekannter Dienstzustand (\(health))", "Unknown service health (\(health))"), symbol: "questionmark.circle", color: palette.warning)
            }
        }
    }

    private var interrupted: Bool { model.status?.recovery?.journal != nil }

    private var step: StackNextStep {
        .next(status: model.status, current: model.statusIsCurrent, busy: model.busy, plan: plan, resumable: model.allows(.resume))
    }

    private var nextStep: some View {
        NextStepCard(step: step,
                     allows: model.allows, run: confirm, readPlan: { read(details: false) }, navigate: navigate)
    }

    private var actionBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                readButtons
                Divider().frame(height: 25)
                lifecycleButtons
                Spacer(minLength: 4)
                actionButton(.purge)
            }
            VStack(alignment: .leading, spacing: 9) {
                HStack { readButtons; Spacer(minLength: 6); actionButton(.purge) }
                lifecycleButtons
            }
            VStack(alignment: .leading, spacing: 9) { readButtons; lifecycleButtons; actionButton(.purge) }
        }
        .controlSize(.large)
    }

    private var readButtons: some View {
        HStack(spacing: 6) {
            Button("Plan", systemImage: "list.bullet.rectangle") { read(details: false) }
                .help(l("Zeigt die geplanten Änderungen, ohne etwas zu verändern (⇧⌘P)", "Shows planned changes without applying them (⇧⌘P)"))
                .accessibilityIdentifier("stack.plan")
            Button("Diff", systemImage: "arrow.left.arrow.right") { read(details: true) }
                .help(l("Plan mit Gründen für jede Änderung (⇧⌘D)", "Plan including the reason for each change (⇧⌘D)"))
                .accessibilityIdentifier("stack.diff")
        }
        .buttonStyle(.bordered)
    }

    private var lifecycleButtons: some View {
        HStack(spacing: 6) { actionButton(.up); actionButton(.apply); actionButton(.down) }
    }

    private func planPanel(_ plan: StackPlan, reading: PlanRead) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(reading.title) · \(plan.actions.count) " + (plan.actions.count == 1 ? l("Änderung", "change") : l("Änderungen", "changes")))
                    .font(.headline)
                Spacer()
                Button(l("Schließen", "Close"), systemImage: "xmark") { self.plan = nil; self.reading = nil }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help(l("Plan schließen", "Close plan"))
            }
            ForEach(Array(plan.actions.enumerated()), id: \.offset) { _, action in
                Divider()
                Text(verbatim: "\(action.action)  \(action.kind) / \(action.name)").font(.body.monospaced())
                if action.breaking { warning(l("Destruktive Änderung", "Destructive change")) }
                if reading.details { Text(action.reason).foregroundStyle(palette.muted) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel()
    }

    @ViewBuilder private func resources(_ status: StackStatus) -> some View {
        let vms = status.inventory?.items ?? []
        let ingress = status.ingress.flatMap { $0.enabled && !$0.routes.isEmpty ? $0 : nil }
        if let ingress, !vms.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    vmPanel(vms).frame(minWidth: 235, maxWidth: .infinity)
                    ProjectIngressView(ingress: ingress).frame(minWidth: 235, maxWidth: .infinity)
                }
                VStack(spacing: 12) { vmPanel(vms); ProjectIngressView(ingress: ingress) }
            }
        } else if !vms.isEmpty {
            vmPanel(vms)
        } else if let ingress {
            ProjectIngressView(ingress: ingress)
        }
    }

    private func vmPanel(_ vms: [ProjectVM]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("VMs (\(vms.count))", systemImage: "desktopcomputer").font(.headline)
            if vms.count > 4 {
                ScrollView { vmRows(vms) }.frame(height: 144)
            } else {
                vmRows(vms)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel()
    }

    private func vmRows(_ vms: [ProjectVM]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(vms) { vm in
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: vm.state == "running" && vm.present ? "circle.fill" : phaseSymbol(vm.present ? vm.state : nil))
                        .font(.caption2)
                        .foregroundStyle(statusColor(vm.present ? vm.state : nil, current: model.statusIsCurrent))
                        .accessibilityHidden(true)
                    Text(verbatim: vm.name).fontWeight(.medium)
                    Spacer(minLength: 6)
                    Text(vm.stateLabel(l)).font(.callout).foregroundStyle(palette.muted)
                    if openVM != nil {
                        Image(systemName: "chevron.forward").font(.caption2).foregroundStyle(palette.muted).accessibilityHidden(true)
                    }
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
                .modifier(OpensVM(open: openVM.map { open in { open(vm) } }))
            }
        }
    }

    private func read(details: Bool) {
        plan = nil
        planError = nil
        reading = PlanRead(details: details)
    }

    @ViewBuilder private var recovery: some View {
        if let snapshot = model.status {
            VStack(alignment: .leading, spacing: 6) {
                Label(l("Apply-Journal", "Apply journal"), systemImage: "book.closed").font(.headline)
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .workspacePanel()
        }
    }

    @ViewBuilder private func actionButton(_ action: StackOperation) -> some View {
        let button = Button(action.label(l), systemImage: action.symbol) { confirm(action) }
        .disabled(!model.allows(action))
        .help(action.explanation(l) + (action.shortcutHint.map { " (\($0))" } ?? ""))
        .accessibilityIdentifier("stack." + action.rawValue)
        switch action {
        case .apply where !step.offersAction: button.buttonStyle(.borderedProminent).tint(palette.accent)
        case .purge:
            button.buttonStyle(.borderless).font(.callout)
                .foregroundStyle(model.allows(action) ? palette.danger : palette.muted.opacity(0.5))
        default: button.buttonStyle(.bordered)
        }
    }

    private func confirm(_ action: StackOperation) {
        confirmation = Confirmation(action: action, journalID: model.status?.recovery?.journal?.id)
    }

    private func warning(_ message: String) -> some View {
        Label { Text(message).textSelection(.enabled) } icon: {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(palette.warning)
        }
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

struct PlanRequest: Equatable {
    let id = UUID()
    let details: Bool
}

private struct OpensVM: ViewModifier {
    let open: (() -> Void)?
    @State private var hovered = false
    @Environment(\.workspacePalette) private var palette

    func body(content: Content) -> some View {
        if let open {
            Button(action: open) { content }
                .buttonStyle(.plain)
                .background(hovered ? palette.accent.opacity(0.08) : .clear)
                .onHover { hovered = $0 }
        } else { content }
    }
}

extension StackOperation {
    var symbol: String {
        switch self {
        case .up: "play.fill"
        case .apply: "arrow.triangle.2.circlepath"
        case .down: "stop.fill"
        case .purge: "trash"
        case .resume: "play.circle"
        case .abort: "xmark.circle"
        }
    }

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

    /// Every operation asks for confirmation in the window.
    func menuLabel(_ l: NativeLanguage) -> String {
        switch self {
        case .up: l("Starten (Up) …", "Start (Up)…")
        case .apply: l("Anwenden (Apply) …", "Apply…")
        case .down: l("Stoppen (Down) …", "Stop (Down)…")
        case .purge: label(l)
        case .resume, .abort: label(l) + l(" …", "…")
        }
    }

    var shortcutHint: String? {
        switch self {
        case .up: "⌥⌘↑"
        case .apply: "⌥⌘↩"
        case .down: "⌥⌘↓"
        default: nil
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

struct ConfirmStackOperation: View {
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
