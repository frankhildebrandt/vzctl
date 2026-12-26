import SupervisorKit
import SwiftUI

/// A failed Git update: its cause, the apply journal it left behind (step,
/// error, whether resume works) and the ways out. Resuming and discarding the
/// journal ask for confirmation first.
struct SourcesFailureNotice: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let model: StackSourcesModel
    let confirmation: StackSourcesConfirmation
    @State private var recovering: Recovery?

    private struct Recovery: Identifiable {
        let operation: StackOperation
        let journal: StackPlan.Journal
        var id: String { operation.rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(l("Letztes Update fehlgeschlagen. Auto-Apply wartet auf neue Commits.",
                    "Last update failed. Auto-apply waits for new commits."),
                  systemImage: "exclamationmark.circle")
                .foregroundStyle(palette.warning)
            if let reason = confirmation.reason {
                Text(reason).font(.callout).foregroundStyle(palette.muted).textSelection(.enabled)
            }
            if let journal = model.journal { details(journal) }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if let journal = model.journal { recoveryButtons(journal) }
                Button(l("Prüfen und anwenden …", "Review and apply…")) { model.confirming = confirmation }
                    .disabled(!model.canUpdate)
                    .help(l("Wendet den Stack erneut an. Ein offenes Journal wird dabei fortgesetzt oder, bei geänderter Konfiguration, verworfen.",
                            "Applies the stack again. An open journal is resumed or, if the config changed, discarded."))
                    .accessibilityIdentifier("sources.pending.review")
                Button(l("Verwerfen", "Dismiss")) { Task { await model.dismissPending() } }
                    .disabled(model.busy)
                    .help(l("Die Meldung schließen. Die geholten Commits bleiben im Checkout.",
                            "Close this notice. The pulled commits stay in the checkout."))
                    .accessibilityIdentifier("sources.pending.dismiss")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel(padding: 12)
        .sheet(item: $recovering) { recovery in
            let journal = recovery.journal
            let prompt = StackOperationPrompt(recovery.operation, mode: journal.mode, purge: journal.purge, language: l)
            ConfirmationSheet(id: "sources.journal." + recovery.operation.rawValue,
                              title: recovery.operation.label(l),
                              message: prompt.message + "\n\nJournal " + journal.id,
                              action: prompt.button, role: prompt.destructive ? .destructive : nil) {
                Task { await model.recoverJournal(recovery.operation, confirmed: journal) }
            }
        }
    }

    private func details(_ journal: StackPlan.Journal) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(l("Journal \(journal.id) hängt bei \(journal.step) (\(journal.status)).",
                   "Journal \(journal.id) stopped at \(journal.step) (\(journal.status))."))
            if let error = journal.error { Text(error).foregroundStyle(palette.muted) }
            Text(journal.resumable
                 ? l("Konfiguration unverändert: Fortsetzen ist möglich.", "Config unchanged: the journal can be resumed.")
                 : l("Konfiguration geändert: Fortsetzen ist nicht möglich. Das Journal verwerfen und neu anwenden.",
                     "Config changed: the journal cannot be resumed. Discard it and apply again."))
        }
        .font(.callout)
        .textSelection(.enabled)
        .accessibilityIdentifier("sources.pending.journal")
    }

    @ViewBuilder private func recoveryButtons(_ journal: StackPlan.Journal) -> some View {
        if journal.resumable {
            Button(l("Journal fortsetzen …", "Resume journal…")) { recovering = Recovery(operation: .resume, journal: journal) }
                .disabled(model.busy || model.stackBusy)
                .accessibilityIdentifier("sources.pending.resume")
        }
        Button(journal.resumable ? l("Journal verwerfen …", "Discard journal…")
                                 : l("Veraltetes Journal verwerfen …", "Discard stale journal…"),
               role: .destructive) { recovering = Recovery(operation: .abort, journal: journal) }
            .disabled(model.busy || model.stackBusy)
            .accessibilityIdentifier("sources.pending.abort")
    }
}
