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

    var tint: Color? {
        switch self {
        case .crt: .green
        case .hotPink: .pink
        case .businessGray: .gray
        default: nil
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

extension NativeLanguage {
    func message(_ reason: String) -> String {
        switch reason {
        case "adminCancelled": self("Admin-Dialog abgebrochen.", "Administrator dialog cancelled.")
        case "offline": self("Supervisor nicht erreichbar. Prüfe, ob er läuft.", "Supervisor unavailable. Check that it is running.")
        case "invalidEndpoint": self("Ungültiger lokaler Supervisor-Endpunkt.", "Invalid local supervisor endpoint.")
        case "invalidToken", "unauthorized", "forbidden": self("Zugriff auf den Supervisor verweigert.", "Access to the supervisor was denied.")
        case "not_found": self("Die angeforderte Ressource fehlt.", "The requested resource was not found.")
        case "invalidPath": self("Dieser Dateipfad ist nicht erlaubt.", "This file path is not permitted.")
        case "invalidURL": self("Ungültige URL. Der OIDC-Issuer benötigt HTTPS.", "Invalid URL. The OIDC issuer requires HTTPS.")
        case "invalidDocument": self("Die Konfiguration ist ungültig.", "The configuration is invalid.")
        case "invalidFolder": self("Im Projektordner fehlt hypernetwork.config.yaml.", "The project folder must contain hypernetwork.config.yaml.")
        case "ambiguousInventory": self("Die VMs lassen sich dem Projekt nicht eindeutig zuordnen.", "The VMs could not be matched to a unique project.")
        case "cli_failed": self("Der CLI-Aufruf ist fehlgeschlagen.", "The CLI command failed.")
        case "noOIDC": self("In der Projektdatei fehlt spec.oidc.", "The project file has no spec.oidc section.")
        case "missingSecret": self("Bitte ein Client-Secret eingeben.", "Enter a client secret.")
        case "invalidClient": self("Die Client-ID fehlt.", "Enter a client ID.")
        case "invalidTenant": self("Der Microsoft-Tenant fehlt.", "Enter a Microsoft tenant.")
        case "changed", "conflict": self("Die Datei wurde geändert. Bitte neu laden.", "The file has changed. Reload before saving.")
        case "busy": self("Die Datei wird gerade bearbeitet.", "Another writer is updating the file.")
        case "fileError": self("Die Datei konnte nicht gelesen oder geschrieben werden.", "The file could not be read or written.")
        case "invalidResponse": self("Unerwartete Antwort des Supervisors.", "Unexpected supervisor response.")
        case "failed_precondition": self("Voraussetzung für die Aktion fehlt.", "A prerequisite for this action is missing.")
        case "bad_request": self("Der Supervisor hat die Anfrage abgelehnt.", "The supervisor rejected the request.")
        default: self("Die Aktion ist fehlgeschlagen.", "The operation failed.")
        }
    }
}

struct IssueNotice: View {
    @Environment(\.language) private var l
    let issue: DiagnosticIssue
    var body: some View {
        Label([l.message(issue.reason), issue.metadata].filter { !$0.isEmpty }.joined(separator: " · "),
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
        VStack(alignment: .leading) {
            HStack {
                Text(l("Fehler dieser Sitzung", "Session errors")).font(.title2.bold())
                Spacer()
                if !session.entries.isEmpty {
                    CopyReport(report: session.entries.map(\.report).joined(separator: "\n"))
                    Button(l("Leeren", "Clear")) { confirmingClear = true }
                }
            }.padding()
            if session.entries.isEmpty {
                ContentUnavailableView(l("Keine Fehler", "No errors"), systemImage: "checkmark.circle")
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
            }
        }
        .alert(l("Fehlerhistorie leeren?", "Clear session errors?"), isPresented: $confirmingClear) {
            Button(l("Leeren", "Clear"), role: .destructive) { session.clear() }
            Button(l("Abbrechen", "Cancel"), role: .cancel) {}
        }
    }
}
