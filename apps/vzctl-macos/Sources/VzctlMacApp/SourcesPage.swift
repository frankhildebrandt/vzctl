import SupervisorKit
import SwiftUI

/// Git sources of one project (`spec.sources`): state per checkout, manual
/// check and update, pause, auto-apply and hook approval.
struct SourcesPage: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let openOperations: () -> Void
    @State private var model: StackSourcesModel
    @State private var approvingHooks = false

    init(project: SupervisorProject, client: SupervisorClient, openOperations: @escaping () -> Void) {
        self.openOperations = openOperations
        _model = State(initialValue: StackSourcesModel(stackID: project.id, api: client))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: "Git-Sources", symbol: WorkspaceSymbol.sources, detail: detail) { actions }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let sources = model.sources { content(sources) }
                    else if model.readError == nil { ProgressView(l("Lade Sources …", "Loading sources…")) }
                    ResourceMessage(error: model.actionError ?? model.readError)
                }
                .padding(.horizontal, 20).padding(.bottom, 20)
                .pageColumn()
            }
        }
        .task { await model.watch() }
        .sheet(item: $model.confirming) { confirmation in
            SourcesConfirmationSheet(confirmation: confirmation) { approve in
                Task { await model.confirm(confirmation, approveHooks: approve) }
            }
        }
        .sheet(isPresented: $approvingHooks) {
            HookApprovalSheet(hooks: model.sources?.hooks ?? [:]) { Task { await model.approveHooks() } }
        }
    }

    // MARK: Header

    private var detail: String? {
        guard let sources = model.sources, !sources.sources.isEmpty else { return nil }
        guard let fetched = sources.lastFetchAt else { return l("Noch nicht geprüft", "Not checked yet") }
        return l("Zuletzt geprüft ", "Last checked ") + fetched.formatted(.relative(presentation: .named))
    }

    @ViewBuilder private var actions: some View {
        if let sources = model.sources, !sources.sources.isEmpty {
            Button { Task { await model.check() } } label: {
                if model.checking { ProgressView().controlSize(.small) } else { Text(l("Jetzt prüfen", "Check now")) }
            }
            .disabled(model.busy || model.checking)
            .accessibilityIdentifier("sources.check")
            pauseControl(sources)
            Button(l("Update", "Update"), systemImage: "arrow.down.circle") { Task { await model.update() } }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canUpdate)
                .accessibilityIdentifier("sources.update")
        }
    }

    @ViewBuilder private func pauseControl(_ sources: StackSources) -> some View {
        if sources.isPaused() {
            Button(l("Fortsetzen", "Resume"), systemImage: "play.fill") { Task { await model.pause(.resume) } }
                .disabled(model.busy)
                .accessibilityIdentifier("sources.resume")
        } else {
            Menu(l("Pausieren", "Pause")) {
                ForEach(SourcesPauseChoice.allCases, id: \.self) { choice in
                    Button(label(choice)) { Task { await model.pause(choice.pause()) } }
                }
            }
            .fixedSize()
            .disabled(model.busy)
            .accessibilityIdentifier("sources.pause")
        }
    }

    private func label(_ choice: SourcesPauseChoice) -> String {
        switch choice {
        case .hour: l("1 Stunde", "1 hour")
        case .tomorrow: l("Bis morgen früh", "Until tomorrow morning")
        case .indefinitely: l("Bis auf Weiteres", "Until resumed")
        }
    }

    // MARK: Content

    @ViewBuilder private func content(_ sources: StackSources) -> some View {
        if sources.sources.isEmpty {
            ContentUnavailableView(l("Keine Git-Sources", "No Git sources"), systemImage: WorkspaceSymbol.sources,
                                   description: Text(l("Trage Repositories unter spec.sources in hypernetwork.config.yaml ein.",
                                                       "Add repositories under spec.sources in hypernetwork.config.yaml.")))
        } else {
            SourcesNotices(model: model, sources: sources, openOperations: openOperations)
            settings(sources)
            ForEach(sources.sources) { SourceCard(source: $0) }
            if !sources.hooks.isEmpty { hooks(sources) }
        }
    }

    private func settings(_ sources: StackSources) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(l("Auto-Apply", "Auto-apply"), isOn: Binding(
                get: { sources.autoApply },
                set: { value in Task { await model.setAutoApply(value) } }))
                .toggleStyle(.switch)
                .disabled(model.busy)
                .accessibilityIdentifier("sources.auto-apply")
            Text(l("Neue Commits werden geholt und angewendet, wenn der Plan nichts ersetzt oder entfernt und die Hooks freigegeben sind. Sonst wartet das Update auf deine Bestätigung.",
                   "New commits are pulled and applied when the plan replaces or removes nothing and the hooks are approved. Otherwise the update waits for your confirmation."))
                .font(.caption).foregroundStyle(palette.muted)
            Text(pollText(sources.pollSeconds)).font(.caption).foregroundStyle(palette.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel()
    }

    private func pollText(_ seconds: Double?) -> String {
        guard let seconds else {
            return l("Keine regelmäßige Prüfung (kein poll gesetzt).", "No periodic check (no poll set).")
        }
        let interval = Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
        return l("Prüft alle \(interval).", "Checks every \(interval).")
    }

    private func hooks(_ sources: StackSources) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Hooks", systemImage: "terminal").font(.headline)
                Spacer()
                if sources.hooksTrusted {
                    WorkspaceStatusPill(title: l("Freigegeben", "Approved"), symbol: "checkmark.seal", color: palette.positive)
                    Button(l("Freigabe entziehen", "Revoke approval")) { Task { await model.revokeHooks() } }
                        .disabled(model.busy)
                        .accessibilityIdentifier("sources.hooks.revoke")
                } else {
                    WorkspaceStatusPill(title: l("Nicht freigegeben", "Not approved"), symbol: "exclamationmark.shield",
                                        color: palette.warning)
                    Button(l("Freigeben …", "Approve…")) { approvingHooks = true }
                        .disabled(model.busy)
                        .accessibilityIdentifier("sources.hooks.approve")
                }
            }
            HookCommands(hooks: sources.hooks)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel()
    }
}
