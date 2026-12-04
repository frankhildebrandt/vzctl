import SupervisorKit
import SwiftUI

/// Title bar of the topology editor: view switch, add and save. Undo, zoom,
/// problems and the inspector toggle float on the canvas
/// (TopologyCanvasControls) so Save stays visible in a default-sized window.
struct TopologyToolbar: ToolbarContent {
    @Bindable var model: TopologyEditorModel
    let l: NativeLanguage

    var body: some ToolbarContent {
        ToolbarItem { viewPicker }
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
        ToolbarItem { save }
    }

    private var viewPicker: some View {
        Picker(l("Ansicht", "View"), selection: $model.view) {
            // Symbols keep the title bar short; the label stays for help and VoiceOver.
            ForEach(TopologyView.allCases) { view in
                Image(systemName: view.symbol).accessibilityLabel(view.label(l)).help(view.label(l)).tag(view)
            }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
        .accessibilityLabel(l("Ansicht", "View"))
        .accessibilityIdentifier("topology.view")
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
