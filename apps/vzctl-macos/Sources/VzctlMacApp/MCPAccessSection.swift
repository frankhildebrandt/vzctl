import SupervisorKit
import SwiftUI

/// Settings section for the local MCP server: endpoint, service state and access tokens.
struct MCPAccessSection: View {
    let client: SupervisorClient
    @Environment(\.language) private var l
    @Environment(SessionDiagnostics.self) private var session
    @State private var status: MCPStatus?
    @State private var tokens: [MCPToken] = []
    @State private var issued: MCPIssuedToken?
    @State private var pendingRevoke: MCPToken?
    @State private var confirmStop = false
    @State private var issue: DiagnosticIssue?
    @State private var busy = true

    var body: some View {
        Section {
            if let status {
                Toggle(l("Lokaler HTTP-Server", "Local HTTP server"), isOn: Binding(
                    get: { status.service.loaded },
                    set: { enabled in
                        if enabled { Task { await setEnabled(true) } }
                        else { confirmStop = true }
                    }
                ))
                .disabled(!status.service.installed)
                .accessibilityIdentifier("mcp.enabled")
                MCPServerStatus(status: status)
            }
            Toggle(l("Fehler dieser Sitzung lokal freigeben", "Share session errors locally"), isOn: Binding(
                get: { session.sharingWithMCP },
                set: { enabled in
                    Task { _ = await perform { try await session.shareWithMCP(enabled) } }
                }
            ))
            .accessibilityIdentifier("mcp.sessionErrors")
            Text(l("Gilt bis zum Beenden der App. Lokale Prozesse dieses Benutzers und MCP-Clients können Zeitpunkt, Aktion, Kategorie und Fehlercodes lesen.",
                   "Until the app quits, local processes of this user and MCP clients can read the time, operation, category and error codes."))
                .font(.caption).foregroundStyle(.secondary)
            ForEach(tokens) { token in
                MCPTokenRow(token: token) { pendingRevoke = token }
            }
            if status != nil && tokens.isEmpty {
                Text(l("Noch keine Tokens.", "No tokens yet.")).foregroundStyle(.secondary)
            }
            if status != nil { MCPTokenForm(create: create) }
            if busy { ProgressView().controlSize(.small) }
            if let issue {
                IssueNotice(issue: issue)
                Button(l("Neu laden", "Reload")) { Task { await load() } }
            }
        } header: {
            Text("MCP")
        } footer: {
            Text(l("Die App erstellt Tokens für alle Projekte ohne Ablaufdatum. Mit der CLI kannst du Lesetokens auf einen Stack und eine Laufzeit begrenzen. Lokale stdio-Clients laufen unabhängig davon.",
                   "The app creates tokens for all projects without an expiry date. Use the CLI to limit read tokens to one stack and set a lifetime. Local stdio clients run independently."))
        }
        .disabled(busy)
        .task { await load() }
        .polling { await follow() }
        .sheet(isPresented: $confirmStop) {
            ConfirmationSheet(id: "mcp.stop", title: l("MCP-Server ausschalten?", "Turn off MCP server?"),
                              message: l("Aktive HTTP-Verbindungen werden getrennt. Tokens werden dadurch nicht widerrufen.",
                                         "Active HTTP connections will close. This does not revoke tokens."),
                              action: l("Ausschalten", "Turn off")) { Task { await setEnabled(false) } }
        }
        .sheet(item: $issued) { MCPSecretSheet(issued: $0, url: status?.url ?? "") }
        .sheet(item: $pendingRevoke) { token in
            ConfirmationSheet(id: "mcp.revoke", title: l("Token „\(token.name)“ widerrufen?", "Revoke token “\(token.name)”?"),
                              message: l("Clients mit diesem Token verlieren sofort den Zugriff.",
                                         "Clients using this token lose access immediately."),
                              action: l("Widerrufen", "Revoke")) { Task { await revoke(token) } }
        }
    }

    /// Runs one supervisor call with the shared busy and error state.
    private func perform(_ work: () async throws -> Void) async -> Bool {
        busy = true
        issue = nil
        defer { busy = false }
        do {
            try await work()
            return true
        } catch {
            if !Task.isCancelled {
                let problem = DiagnosticIssue(error)
                issue = problem
                session.record(.mcpAccess, problem)
            }
            return false
        }
    }

    private func load() async {
        _ = await perform {
            async let nextStatus = client.mcpStatus()
            async let nextTokens = client.mcpTokens()
            (status, tokens) = try await (nextStatus, nextTokens)
        }
    }

    /// Shows tokens and a server state changed by the CLI.
    private func follow() async {
        guard status != nil, !busy,
              let latest = try? await (client.mcpStatus(), client.mcpTokens()), !busy, !Task.isCancelled else { return }
        if status != latest.0 { status = latest.0 }
        if tokens != latest.1 { tokens = latest.1 }
    }

    private func setEnabled(_ enabled: Bool) async {
        guard !busy else { return }
        _ = await perform { status = try await client.setMCPEnabled(enabled) }
    }

    private func create(_ name: String, _ scope: MCPTokenScope) async -> Bool {
        let created = await perform { issued = try await client.createMCPToken(name: name, scope: scope) }
        if created { await load() }
        return created
    }

    private func revoke(_ token: MCPToken) async {
        if await perform({ try await client.revokeMCPToken(id: token.id) }) { await load() }
    }
}

/// Endpoint URL and LaunchAgent state of the MCP server.
private struct MCPServerStatus: View {
    let status: MCPStatus
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        LabeledContent(l("Endpunkt", "Endpoint")) {
            Text(verbatim: status.url).textSelection(.enabled).accessibilityIdentifier("mcp.url")
        }
        LabeledContent(l("Dienst", "Service")) {
            WorkspaceStatusPill(title: state.0, symbol: state.1, color: state.2).fixedSize()
                .accessibilityIdentifier("mcp.service")
        }
    }

    private var state: (String, String, Color) {
        if status.service.loaded { return (l("Läuft", "Running"), "checkmark.circle", palette.positive) }
        if status.service.installed { return (l("Aus", "Off"), "pause.circle", palette.muted) }
        return (l("Nicht installiert", "Not installed"), "xmark.circle", palette.muted)
    }
}

/// Show the limits of tokens issued through the CLI or REST, too.
private struct MCPTokenRow: View {
    let token: MCPToken
    let revoke: () -> Void
    @Environment(\.language) private var l

    var body: some View {
        LabeledContent {
            Button(l("Widerrufen …", "Revoke…"), role: .destructive, action: revoke)
                .destructiveAction()
                .accessibilityIdentifier("mcp.token.revoke." + token.id)
        } label: {
            Text(token.name)
            let format = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: l.locale)
            Text(verbatim: token.scope.rawValue + " · " + token.created.formatted(format))
            if let stackID = token.stackID, let project = token.project {
                Text(verbatim: "Stack \(stackID) · \(project)").help(token.stackPath ?? "")
            }
            if let expires = token.expires {
                let date = expires.formatted(format)
                Text(l("Gültig bis \(date)", "Expires \(date)"))
            }
        }
        .accessibilityIdentifier("mcp.token." + token.id)
    }
}
