import Foundation

/// Resolve feedback when it is displayed. A retained job or error can outlive
/// the language in which it was started.
public struct NativeMessage: Equatable, LocalizedError, Sendable {
    private let german: String
    private let english: String

    public init(_ german: String, _ english: String) {
        self.german = german
        self.english = english
    }

    public init(verbatim: String) { self.init(verbatim, verbatim) }

    public init(_ error: any Error) {
        if let message = error as? NativeMessage {
            self = message
        } else if let topology = error as? TopologyWriteError {
            self = topology.message
        } else {
            let issue = DiagnosticIssue(error)
            self.init(NativeLanguage.deDE.description(of: issue), NativeLanguage.enUS.description(of: issue))
        }
    }

    public func text(_ l: NativeLanguage) -> String { l(german, english) }
    public var errorDescription: String? { text(.system) }

    public func appending(_ detail: NativeMessage) -> NativeMessage {
        NativeMessage(german + " " + detail.german, english + " " + detail.english)
    }
}

public extension NativeLanguage {
    func description(of issue: DiagnosticIssue) -> String {
        [message(issue.reason), issue.metadata].filter { !$0.isEmpty }.joined(separator: " · ")
    }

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
        case "secretStagingUnsupported":
            self("Bitte aktualisiere den Supervisor, um Projekt-Secret und Konfiguration gemeinsam zu speichern.",
                 "Update the supervisor to save the project secret and configuration together.")
        case "secretSaveFailed":
            self("Das Projekt-Secret konnte nicht gespeichert werden. Bitte erneut versuchen.",
                 "The project secret could not be saved. Please try again.")
        case "missingSecret": self("Bitte ein Client-Secret eingeben.", "Enter a client secret.")
        case "invalidClient": self("Die Client-ID fehlt.", "Enter a client ID.")
        case "invalidTenant": self("Der Microsoft-Tenant fehlt.", "Enter a Microsoft tenant.")
        case "changed", "conflict": self("Die Datei wurde geändert. Bitte neu laden.", "The file has changed. Reload before saving.")
        case "busy": self("Die Datei wird gerade bearbeitet.", "Another writer is updating the file.")
        case "fileError": self("Die Datei konnte nicht gelesen oder geschrieben werden.", "The file could not be read or written.")
        case "invalidResponse": self("Unerwartete Antwort des Supervisors.", "Unexpected supervisor response.")
        case "invalidEventStream":
            self("Der Supervisor hat keinen gültigen Ereignisstrom geliefert.", "The supervisor returned an invalid event stream.")
        case "invalidLogSnapshot":
            self("Das bisherige VM-Log konnte nicht gelesen werden.", "The VM log snapshot could not be read.")
        case "invalidLogEvent":
            self("Eine Zeile im VM-Livestream hat ein ungültiges Format.", "A VM live log line has an invalid format.")
        case "streamClosed":
            self("Der Ereignisstrom wurde unterbrochen.", "The event stream was interrupted.")
        case "failed_precondition": self("Voraussetzung für die Aktion fehlt.", "A prerequisite for this action is missing.")
        case "bad_request": self("Der Supervisor hat die Anfrage abgelehnt.", "The supervisor rejected the request.")
        default: self("Die Aktion ist fehlgeschlagen.", "The operation failed.")
        }
    }
}
