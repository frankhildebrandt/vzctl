import SupervisorKit
import SwiftUI

/// Title bar of the topology editor: view switch, add, undo, zoom, problems,
/// inspector and save. Replaces the former bar inside the page.
struct TopologyToolbar: ToolbarContent {
    @Bindable var model: TopologyEditorModel
    let l: NativeLanguage
    let palette: WorkspacePalette

    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) { viewPicker }
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            Button(l("Netz anlegen", "Create network"), systemImage: "rectangle.stack.badge.plus") { model.createNetwork() }
                .help(l("Netz anlegen", "Create network"))
                .disabled(!model.canEdit)
                .accessibilityIdentifier("topology.add.net")
            Button(l("VM anlegen", "Create VM"), systemImage: "macwindow.badge.plus") { model.createVM() }
                .help(l("VM anlegen", "Create VM"))
                .disabled(!model.canEdit || model.document?.networks.isEmpty != false)
                .accessibilityIdentifier("topology.add.vm")
        }
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            Button(l("Widerrufen", "Undo"), systemImage: "arrow.uturn.backward") { model.undo() }
                .keyboardShortcut("z", modifiers: .command)
                .help(l("Widerrufen", "Undo"))
                .disabled(!model.canUndo || model.isTyping)
                .accessibilityIdentifier("topology.undo")
            Button(l("Wiederholen", "Redo"), systemImage: "arrow.uturn.forward") { model.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .help(l("Wiederholen", "Redo"))
                .disabled(!model.canRedo || model.isTyping)
                .accessibilityIdentifier("topology.redo")
        }
        if model.view == .map {
            ToolbarSpacer(.fixed)
            ToolbarItemGroup { zoom }
        }
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            problems
            Button(l("Eigenschaften ein- oder ausblenden", "Show or hide inspector"), systemImage: "sidebar.trailing") {
                model.inspectorVisible.toggle()
            }
            .help(l("Eigenschaften ein- oder ausblenden", "Show or hide inspector"))
            .accessibilityIdentifier("topology.inspector-toggle")
        }
        ToolbarSpacer(.fixed)
        ToolbarItem { save }
    }

    private var viewPicker: some View {
        Picker(l("Ansicht", "View"), selection: $model.view) {
            ForEach(TopologyView.allCases) { view in Text(view.label(l)).tag(view) }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
        .accessibilityLabel(l("Ansicht", "View"))
        .accessibilityIdentifier("topology.view")
    }

    @ViewBuilder private var zoom: some View {
        Button(l("Verkleinern", "Zoom out"), systemImage: "minus.magnifyingglass") { model.zoomOut() }
            .help(l("Verkleinern", "Zoom out")).accessibilityIdentifier("topology.zoom.out")
        Button("\(Int((model.effectiveZoom * 100).rounded())) %") { model.actualSize() }
            .monospacedDigit()
            .help(l("Originalgröße", "Actual size")).accessibilityIdentifier("topology.zoom.actual")
        Button(l("Vergrößern", "Zoom in"), systemImage: "plus.magnifyingglass") { model.zoomIn() }
            .help(l("Vergrößern", "Zoom in")).accessibilityIdentifier("topology.zoom.in")
        Button(l("Einpassen", "Fit"), systemImage: "arrow.up.left.and.down.right.and.arrow.up.right.and.down.left") { model.zoomToFit() }
            .help(l("Einpassen", "Fit")).accessibilityIdentifier("topology.zoom.fit")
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
            .help(l("Probleme", "Problems"))
            .accessibilityLabel(l("\(errors + warnings) Probleme", "\(errors + warnings) problems"))
            .accessibilityIdentifier("topology.problems")
        } else {
            Button(l("Geprüft", "Checked"), systemImage: "checkmark.circle") {}
                .foregroundStyle(palette.positive)
                .help(l("Keine Probleme gefunden", "No problems found"))
                .allowsHitTesting(false)
        }
    }

    private var save: some View {
        Button { model.requestSave() } label: {
            if model.saving { ProgressView().controlSize(.small) } else { Text(l("Speichern", "Save")) }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut("s", modifiers: .command)
        .disabled(!model.hasChanges || !model.canEdit)
        .help(l("Änderungen ansehen und speichern", "Review and save changes"))
        .accessibilityLabel(l("Speichern", "Save"))
        .accessibilityIdentifier("topology.save")
    }
}
