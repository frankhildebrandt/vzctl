import AppKit
import SupervisorKit
import SwiftUI

extension EnvironmentValues {
    @Entry var language: NativeLanguage = .system
}

extension NativeTheme {
    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light, .businessGray: .light
        case .dark, .crt, .hotPink: .dark
        }
    }

    func label(_ l: NativeLanguage) -> String {
        switch self {
        case .system: l("Systemstandard", "System default")
        case .light: l("Hell", "Light")
        case .dark: l("Dunkel", "Dark")
        case .crt: "CRT"
        case .hotPink: "Hot Pink"
        case .businessGray: "Business Gray"
        }
    }
}

struct ConfirmationSheet: View {
    let id: String
    let title: String
    let message: String
    let action: String
    let accept: () -> Void
    @Environment(\.language) private var l
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.headline)
            Text(message).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(l("Abbrechen", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(id + ".cancel")
                Button(action, role: .destructive) { dismiss(); accept() }
                    .accessibilityIdentifier(id + ".accept")
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

struct IssueNotice: View {
    @Environment(\.language) private var l
    let issue: DiagnosticIssue
    var body: some View {
        Label(l.description(of: issue),
              systemImage: "exclamationmark.triangle")
            .textSelection(.enabled)
            .accessibilityIdentifier("diagnostics.notice")
    }
}

struct CopyReport: View {
    @Environment(\.language) private var l
    let report: String
    @State private var copied = false
    var body: some View {
        Button(copied ? l("Kopiert", "Copied") : l("Diagnose kopieren", "Copy diagnostics"),
               systemImage: copied ? "checkmark" : "doc.on.doc") {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(report, forType: .string)
        }
        .onChange(of: report) { copied = false }
        .accessibilityIdentifier("diagnostics.copy")
    }
}

struct ErrorHistoryView: View {
    @Environment(\.language) private var l
    @Environment(SessionDiagnostics.self) private var session
    @State private var confirmingClear = false
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: l("Fehler dieser Sitzung", "Session errors"), symbol: "exclamationmark.triangle") {
                if !session.entries.isEmpty {
                    CopyReport(report: session.entries.map(\.report).joined(separator: "\n"))
                    Button(l("Leeren", "Clear")) { confirmingClear = true }
                }
            }
            if session.entries.isEmpty {
                ContentUnavailableView(l("Keine Fehler", "No errors"), systemImage: "checkmark.circle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(session.entries) { entry in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(entry.operation.rawValue).bold()
                            Text(entry.date, style: .time)
                            Spacer()
                            CopyReport(report: entry.report)
                        }
                        IssueNotice(issue: entry.issue)
                    }.padding(.vertical, 4)
                }
                .scrollContentBackground(.hidden)
            }
        }
        .alert(l("Fehlerhistorie leeren?", "Clear session errors?"), isPresented: $confirmingClear) {
            Button(l("Leeren", "Clear"), role: .destructive) { session.clear() }
            Button(l("Abbrechen", "Cancel"), role: .cancel) {}
        }
    }
}
