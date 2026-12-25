import SupervisorKit
import SwiftUI

/// Errors recorded in this session, in one list panel. Copying all entries and
/// clearing sit in the title bar; each row copies itself from its menus.
struct ErrorHistoryView: View {
    @Environment(\.language) private var l
    @Environment(SessionDiagnostics.self) private var session
    @State private var confirmingClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: l("Fehler dieser Sitzung", "Session errors"), symbol: "exclamationmark.triangle", detail: summary)
            if session.entries.isEmpty {
                ContentUnavailableView(l("Keine Fehler", "No errors"), systemImage: "checkmark.circle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(session.entries.enumerated()), id: \.element.id) { index, entry in
                            if index > 0 { Divider() }
                            ErrorHistoryRow(entry: entry)
                        }
                    }
                    .workspacePanel(padding: 0)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("errors.list")
                    .padding(.horizontal, 20).padding(.bottom, 20)
                    .pageColumn()
                }
            }
        }
        .toolbar { pageActions }
        .alert(l("Fehlerhistorie leeren?", "Clear session errors?"), isPresented: $confirmingClear) {
            Button(l("Leeren", "Clear"), role: .destructive) { session.clear() }
            Button(l("Abbrechen", "Cancel"), role: .cancel) {}
        }
    }

    private var summary: String? {
        let count = session.entries.count
        guard count > 0 else { return nil }
        return count == 1 ? l("1 Fehler", "1 error") : l("\(count) Fehler", "\(count) errors")
    }

    /// Copy every entry and clear the history (after confirmation).
    @ToolbarContentBuilder private var pageActions: some ToolbarContent {
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            CopyReport(report: session.entries.map(\.report).joined(separator: "\n"))
                .disabled(session.entries.isEmpty)
                .help(l("Alle Fehler kopieren", "Copy all errors"))
            Button(l("Leeren", "Clear"), systemImage: "trash", role: .destructive) { confirmingClear = true }
                .disabled(session.entries.isEmpty)
                .help(l("Fehlerhistorie leeren …", "Clear session errors…"))
                .accessibilityIdentifier("errors.clear")
        }
    }
}

/// One recorded error: operation, time and the readable description.
private struct ErrorHistoryRow: View {
    let entry: DiagnosticEntry
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(palette.danger).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(verbatim: entry.operation.rawValue).font(.body.monospaced().weight(.semibold)).foregroundStyle(palette.ink)
                    Text(entry.date, style: .time).foregroundStyle(palette.muted)
                }
                Text(verbatim: l.description(of: entry.issue)).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .textSelection(.enabled)
            Spacer(minLength: 8)
            Menu { copyButton } label: { Image(systemName: "ellipsis") }
                .menuIndicator(.hidden).buttonStyle(.borderless).fixedSize()
                .help(l("Weitere Aktionen", "More actions"))
                .accessibilityLabel(l("Weitere Aktionen", "More actions"))
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .contentShape(Rectangle())
        .contextMenu { copyButton }
        .accessibilityElement(children: .contain)
    }

    private var copyButton: some View {
        Button(l("Diagnose kopieren", "Copy diagnostics"), systemImage: "doc.on.doc") { ProjectFolder.copy(entry.report) }
            .accessibilityIdentifier("errors.entry.copy")
    }
}
