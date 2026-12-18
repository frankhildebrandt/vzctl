import SupervisorKit
import SwiftUI

extension MCPTokenScope {
    /// One line on what a client may do with this scope.
    func summary(_ l: NativeLanguage) -> String {
        switch self {
        case .read: l("Status, Logs und Debug-Daten lesen.", "Read status, logs and debug data.")
        case .control: l("Lifecycle, Apply und Exec in VMs.", "Lifecycle, apply and exec in VMs.")
        case .admin: l("Host-Dienste, Löschen/Purge und beliebige vzctl-Befehle.",
                       "Host services, delete/purge and generic vzctl commands.")
        }
    }
}

/// Name and scope of a new MCP token. `create` returns true once the token exists.
struct MCPTokenForm: View {
    let create: (String, MCPTokenScope) async -> Bool
    @Environment(\.language) private var l
    @State private var name = ""
    @State private var scope = MCPTokenScope.read

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        TextField(l("Name des Clients", "Client name"), text: $name, prompt: Text(verbatim: "claude-code"))
            .accessibilityIdentifier("mcp.token.name")
        Picker(l("Berechtigung", "Scope"), selection: $scope) {
            ForEach(MCPTokenScope.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("mcp.token.scope")
        Text(scope.summary(l)).foregroundStyle(.secondary)
        Button(l("Token erstellen", "Create token"), systemImage: "plus") { submit() }
            .disabled(trimmed.isEmpty || trimmed.hasPrefix("-"))
            .accessibilityIdentifier("mcp.token.create")
    }

    private func submit() {
        let value = trimmed
        Task { if await create(value, scope) { name = "" } }
    }
}
