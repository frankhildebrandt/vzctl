import AppKit
import SupervisorKit
import SwiftUI

/// Shows a new token's secret once, with ready-to-paste client configurations.
struct MCPSecretSheet: View {
    let issued: MCPIssuedToken
    let url: String
    @Environment(\.language) private var l
    @Environment(\.dismiss) private var dismiss

    private var snippets: MCPClientSnippets { MCPClientSnippets(url: url, secret: issued.secret) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l("Token „\(issued.token.name)“ erstellt", "Token “\(issued.token.name)” created")).font(.headline)
            Label(l("Das Secret wird nur jetzt angezeigt und kann später nicht erneut abgerufen werden.",
                    "The secret is shown only now and cannot be retrieved again."),
                  systemImage: "exclamationmark.triangle")
                .fixedSize(horizontal: false, vertical: true)
            CopyableText(title: "Secret", text: issued.secret, id: "mcp.secret")
            CopyableText(title: "Claude Code", text: snippets.claudeCode, id: "mcp.snippet.claude")
            CopyableText(title: l("JSON-Konfiguration", "JSON configuration"), text: snippets.json, id: "mcp.snippet.json")
            HStack {
                Spacer()
                Button(l("Fertig", "Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("mcp.secret.done")
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

/// Monospaced, selectable text with a copy button.
private struct CopyableText: View {
    let title: String
    let text: String
    let id: String
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Button(copied ? l("Kopiert", "Copied") : l("Kopieren", "Copy"),
                       systemImage: copied ? "checkmark" : "doc.on.doc") { copy() }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier(id + ".copy")
            }
            Text(verbatim: text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(palette.console, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityIdentifier(id)
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(text, forType: .string)
    }
}
