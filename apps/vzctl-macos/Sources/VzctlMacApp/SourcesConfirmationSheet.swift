import SupervisorKit
import SwiftUI

/// Consent before an update runs without the gate: shows the breaking plan
/// actions and the hooks that are not approved yet.
struct SourcesConfirmationSheet: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    @Environment(\.dismiss) private var dismiss
    let confirmation: StackSourcesConfirmation
    let canApply: Bool
    let accept: (_ approveHooks: Bool) -> Void
    @State private var approveHooks = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            Text(message).fixedSize(horizontal: false, vertical: true)
            if let reason = confirmation.reason {
                Text(reason).font(.callout).foregroundStyle(palette.muted).textSelection(.enabled)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !confirmation.breaking.isEmpty { breaking }
                    if !confirmation.unapprovedHooks.isEmpty {
                        Text(l("Diese Hooks laufen auf dem Mac:", "These hooks run on the Mac:"))
                            .font(.subheadline.weight(.semibold))
                        HookCommands(hooks: confirmation.unapprovedHooks)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 280)
            if !confirmation.unapprovedHooks.isEmpty {
                Toggle(l("Hooks freigeben, damit Auto-Updates sie künftig ausführen dürfen",
                         "Approve hooks so future auto-updates may run them"), isOn: $approveHooks)
                    .accessibilityIdentifier("sources.confirm.approve-hooks")
            }
            HStack {
                Spacer()
                Button(l("Abbrechen", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("sources.confirm.cancel")
                Button(l("Anwenden", "Apply"), role: .destructive) { dismiss(); accept(approveHooks) }
                    .disabled(!canApply)
                    .accessibilityIdentifier("sources.confirm.accept")
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private var title: String {
        switch confirmation.cause {
        case .awaiting: l("Update anwenden?", "Apply update?")
        case .failed: l("Update erneut anwenden?", "Apply update again?")
        }
    }

    private var message: String {
        switch confirmation.cause {
        case .awaiting:
            l("Die neuen Commits sind geholt, aber noch nicht angewendet. Das Update braucht deine Bestätigung.",
              "The new commits are pulled but not applied yet. The update needs your confirmation.")
        case .failed:
            l("Das letzte Update ist fehlgeschlagen. Erneut anwenden führt apply mit dem aktuellen Stand aus.",
              "The last update failed. Applying again runs apply with the current checkout.")
        }
    }

    private var breaking: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(l("Diese Änderungen ersetzen oder entfernen Ressourcen:", "These changes replace or remove resources:"))
                .font(.subheadline.weight(.semibold))
            ForEach(Array(confirmation.breaking.enumerated()), id: \.offset) { _, action in
                VStack(alignment: .leading, spacing: 1) {
                    Label("\(action.action) \(action.kind) \(action.name)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(palette.warning)
                    if !action.reason.isEmpty { Text(action.reason).font(.caption).foregroundStyle(palette.muted) }
                }
            }
        }
    }
}

/// Approval of the declared hooks without running an update.
struct HookApprovalSheet: View {
    @Environment(\.language) private var l
    @Environment(\.dismiss) private var dismiss
    let hooks: [String: StackSources.Hooks]
    let accept: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l("Hooks freigeben?", "Approve hooks?")).font(.headline)
            Text(l("Auto-Updates dürfen diese Befehle danach ohne Rückfrage auf dem Mac ausführen. Ändern sich die Hooks, ist eine neue Freigabe nötig.",
                   "Auto-updates may then run these commands on the Mac without asking. Changed hooks need a new approval."))
                .fixedSize(horizontal: false, vertical: true)
            ScrollView { HookCommands(hooks: hooks).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(maxHeight: 280)
            HStack {
                Spacer()
                Button(l("Abbrechen", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("sources.hooks.cancel")
                Button(l("Freigeben", "Approve"), role: .destructive) { dismiss(); accept() }
                    .accessibilityIdentifier("sources.hooks.accept")
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

/// Hook commands per source and phase, verbatim.
struct HookCommands: View {
    @Environment(\.workspacePalette) private var palette
    let hooks: [String: StackSources.Hooks]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(hooks.keys.sorted(), id: \.self) { name in
                if let entry = hooks[name] {
                    phase("preApply", name, entry.preApply ?? [])
                    phase("postApply", name, entry.postApply ?? [])
                }
            }
        }
    }

    @ViewBuilder private func phase(_ phase: String, _ source: String, _ commands: [String]) -> some View {
        if !commands.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(source) · \(phase)").font(.caption).foregroundStyle(palette.muted)
                ForEach(Array(commands.enumerated()), id: \.offset) { _, command in
                    Text(command).font(.callout.monospaced()).textSelection(.enabled)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.raised, in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }
}
