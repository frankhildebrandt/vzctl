import SupervisorKit
import SwiftUI

/// Floating controls at the bottom of the topology canvas: undo, zoom (map
/// only), the problem count and the inspector toggle.
struct TopologyCanvasControls: View {
    @Bindable var model: TopologyEditorModel
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        HStack(spacing: 2) {
            control(l("Widerrufen", "Undo"), "arrow.uturn.backward", id: "topology.undo") { model.undo() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!model.canUndo || model.isTyping)
            control(l("Wiederholen", "Redo"), "arrow.uturn.forward", id: "topology.redo") { model.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!model.canRedo || model.isTyping)
            if model.view == .map {
                Divider().frame(height: 16).padding(.horizontal, 4)
                control(l("Verkleinern", "Zoom out"), "minus.magnifyingglass", id: "topology.zoom.out") { model.zoomOut() }
                Button("\(Int((model.effectiveZoom * 100).rounded())) %") { model.actualSize() }
                    .monospacedDigit().frame(minWidth: 44)
                    .help(l("Originalgröße", "Actual size"))
                    .accessibilityIdentifier("topology.zoom.actual")
                control(l("Vergrößern", "Zoom in"), "plus.magnifyingglass", id: "topology.zoom.in") { model.zoomIn() }
                control(l("Einpassen", "Fit"), "arrow.up.left.and.down.right.and.arrow.up.right.and.down.left",
                        id: "topology.zoom.fit") { model.zoomToFit() }
            }
            Divider().frame(height: 16).padding(.horizontal, 4)
            problems
            control(l("Eigenschaften ein- oder ausblenden", "Show or hide inspector"), "sidebar.trailing",
                    id: "topology.inspector-toggle") { model.inspectorVisible.toggle() }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(palette.surface, in: Capsule())
        .overlay { Capsule().strokeBorder(palette.line).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .padding(14)
    }

    /// Problem count with a menu that reveals each element; a check mark when clean.
    @ViewBuilder private var problems: some View {
        let errors = model.issues.count { $0.severity == .error }
        let warnings = model.issues.count { $0.severity == .warning }
        if errors + warnings > 0 {
            Menu {
                ForEach(model.issues) { issue in
                    Button(issue.message.text(l)) { if let element = issue.element { model.reveal(element) } }
                }
            } label: {
                Label("\(errors + warnings)", systemImage: errors > 0 ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(errors > 0 ? palette.danger : palette.warning)
            }
            .menuStyle(.button).menuIndicator(.hidden).fixedSize()
            .help(l("Probleme", "Problems"))
            .accessibilityLabel(l("\(errors + warnings) Probleme", "\(errors + warnings) problems"))
            .accessibilityIdentifier("topology.problems")
        } else {
            Image(systemName: "checkmark.circle").foregroundStyle(palette.positive)
                .frame(width: 26, height: 22)
                .help(l("Keine Probleme gefunden", "No problems found"))
                .accessibilityLabel(l("Geprüft", "Checked"))
        }
    }

    private func control(_ title: String, _ symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly)
            .frame(width: 26, height: 22)
            .help(title)
            .accessibilityIdentifier(id)
    }
}
