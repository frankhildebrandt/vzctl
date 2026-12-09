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
    @State private var issue: DiagnosticIssue?
    @State private var busy = true

    var body: some View {
        Section {
            if let status { MCPServerStatus(status: status) }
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
            Text(l("Zugangstokens für KI-Clients wie Claude Code. Jeder Client sollte ein eigenes Token erhalten.",
                   "Access tokens for AI clients such as Claude Code. Give every client its own token."))
        }
        .disabled(busy)
        .task { await load() }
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
        if status.service.installed { return (l("Nicht geladen", "Not loaded"), "pause.circle", palette.warning) }
        return (l("Nicht installiert", "Not installed"), "xmark.circle", palette.muted)
    }
}

/// One token: name, scope, creation date and a revoke button.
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
            let created = token.created.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: l.locale))
            Text(verbatim: token.scope.rawValue + " · " + created)
        }
        .accessibilityIdentifier("mcp.token." + token.id)
    }
}
