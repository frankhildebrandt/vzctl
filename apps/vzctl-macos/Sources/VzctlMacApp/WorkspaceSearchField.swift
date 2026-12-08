import SupervisorKit
import SwiftUI

/// Filter field in the workspace palette: magnifier, plain text, clear button.
/// Replaces `.roundedBorder`, whose AppKit fill clashes with the dark canvas.
struct WorkspaceSearchField: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let prompt: String
    @Binding var text: String
    var identifier = "search"

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(palette.muted)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .accessibilityIdentifier(identifier)
            if !text.isEmpty {
                Button(l("Suche leeren", "Clear search"), systemImage: "xmark.circle.fill") { text = "" }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(palette.muted)
            }
        }
        .workspaceField()
    }
}

/// Raised, rounded fill for plain text fields on the workspace canvas.
private struct WorkspaceField: ViewModifier {
    @Environment(\.workspacePalette) private var palette

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .padding(.horizontal, 8).frame(height: 28)
            .background(palette.raised, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(palette.line).allowsHitTesting(false) }
    }
}

extension View {
    /// Text field look of the workspace; replaces `.roundedBorder`.
    func workspaceField() -> some View { modifier(WorkspaceField()) }
}
