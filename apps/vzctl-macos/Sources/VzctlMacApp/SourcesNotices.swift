import SupervisorKit
import SwiftUI

/// What needs attention on the sources page: a running or pending update,
/// another stack job, a pause and the watcher's last error.
struct SourcesNotices: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let model: StackSourcesModel
    let sources: StackSources
    let openOperations: () -> Void

    var body: some View {
        if model.updating {
            notice(l("Update läuft …", "Update running…"), symbol: "arrow.down.circle", color: palette.accent) {
                ProgressView().controlSize(.small)
                Button(l("Details", "Details")) { openOperations() }
            }
        } else if model.stackBusy {
            notice(l("Ein anderer Stack-Vorgang läuft. Updates warten, bis er fertig ist.",
                     "Another stack operation is running. Updates wait until it ends."),
                   symbol: "hourglass", color: palette.muted) {
                Button(l("Details", "Details")) { openOperations() }
            }
        }
        if let confirmation = sources.confirmation, !model.updating { pending(confirmation) }
        if sources.hasTemporaryCheckout {
            notice(l("Git-Updates pausieren, solange ein temporärer Branch aktiv ist.",
                     "Git updates are paused while a temporary branch is active."),
                   symbol: "pause.circle", color: palette.muted) { EmptyView() }
        }
        if let until = sources.pausedUntil, sources.isPaused() {
            notice(paused(until), symbol: "pause.circle", color: palette.muted) { EmptyView() }
        }
        if let error = sources.lastError {
            notice(error, symbol: "exclamationmark.triangle", color: palette.warning) { EmptyView() }
        }
    }

    private func pending(_ confirmation: StackSourcesConfirmation) -> some View {
        let title = confirmation.cause == .awaiting
            ? l("Update wartet auf Bestätigung. Auto-Apply ruht bis dahin.",
                "Update awaits confirmation. Auto-apply rests until then.")
            : l("Letztes Update fehlgeschlagen. Auto-Apply ruht bis zu einem erfolgreichen Update.",
                "Last update failed. Auto-apply rests until an update succeeds.")
        return notice(title, symbol: "exclamationmark.circle", color: palette.warning) {
            Button(l("Prüfen und anwenden …", "Review and apply…")) { model.confirming = confirmation }
                .disabled(!model.canUpdate)
                .accessibilityIdentifier("sources.pending.review")
            Button(l("Verwerfen", "Dismiss")) { Task { await model.dismissPending() } }
                .disabled(model.busy)
                .help(l("Die geholten Commits bleiben im Checkout; Auto-Apply läuft wieder für künftige Updates.",
                        "The pulled commits stay in the checkout; auto-apply resumes for future updates."))
                .accessibilityIdentifier("sources.pending.dismiss")
        }
    }

    private func paused(_ until: Date) -> String {
        guard until.timeIntervalSinceNow < 365 * 86_400 else { return l("Pausiert bis auf Weiteres.", "Paused until resumed.") }
        let time = until.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: l.locale))
        return l("Pausiert bis \(time). Es wird nicht automatisch geprüft oder aktualisiert.",
                 "Paused until \(time). No automatic checks or updates.")
    }

    private func notice(_ text: String, symbol: String, color: Color,
                        @ViewBuilder actions: () -> some View) -> some View {
        HStack(spacing: 10) {
            Label(text, systemImage: symbol).foregroundStyle(color).textSelection(.enabled)
            Spacer(minLength: 8)
            actions()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel(padding: 12)
    }
}
