import SupervisorKit
import SwiftUI

/// Rows of one group in a single panel, separated by dividers, with an
/// optional small section title above the panel.
struct WorkspaceListPanel<Content: View>: View {
    @Environment(\.workspacePalette) private var palette
    var title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(verbatim: title)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(palette.muted)
                    .padding(.leading, 4)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { Divider().overlay(palette.line) }
                        row
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .workspacePanel(padding: 0)
        }
    }
}

/// One row of a workspace list. A click opens the object; secondary actions
/// live in the context menu and in the trailing ellipsis menu. Rows without
/// an open action only show their content.
struct WorkspaceListRow<Content: View, Actions: View>: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let identifier: String
    var open: (() -> Void)?
    @ViewBuilder var content: Content
    @ViewBuilder var actions: Actions
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 6) {
            main
            Menu { actions } label: { Image(systemName: "ellipsis") }
                .menuIndicator(.hidden).buttonStyle(.borderless).fixedSize()
                .help(l("Weitere Aktionen", "More actions"))
                .accessibilityLabel(l("Weitere Aktionen", "More actions"))
        }
        .padding(.leading, 14).padding(.trailing, 10).padding(.vertical, 8)
        .background(hovered && open != nil ? palette.accent.opacity(0.06) : .clear)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu { actions }
    }

    @ViewBuilder private var main: some View {
        let label = content.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        if let open {
            Button(action: open) { label }
                .buttonStyle(.plain)
                .accessibilityIdentifier(identifier)
        } else {
            label
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(identifier)
        }
    }
}

/// Accent tile with an object symbol, as in page headers but row sized.
struct WorkspaceRowSymbol: View {
    @Environment(\.workspacePalette) private var palette
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .foregroundStyle(palette.accent)
            .frame(width: 28, height: 28)
            .background(palette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityHidden(true)
    }
}
