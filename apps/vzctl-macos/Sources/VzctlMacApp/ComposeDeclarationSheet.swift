import SupervisorKit
import SwiftUI
import UniformTypeIdentifiers

/// Adds or edits a `vms.<vm>.composeFiles` entry: file, profiles, env files
/// and build policy. The file stays the source of truth for its services.
struct ComposeDeclarationSheet: View {
    private enum Choice { case file, envFile }

    let stackFolder: String
    let isNew: Bool
    /// Applies the entry to the topology draft; a thrown message stays in the sheet.
    let save: (TopologyDocument.ComposeFile) throws -> Void
    @State var draft: ComposeDraft
    @State private var error: NativeMessage?
    @State private var choice = Choice.file
    @State private var choosing = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField(l("Compose-Datei", "Compose file"), text: $draft.file, prompt: Text("compose.yaml"))
                        .accessibilityIdentifier("workload.compose.file")
                    Button(l("Wählen …", "Choose…")) { choose(.file) }
                }
                TextField(l("Profile (durch Komma getrennt)", "Profiles (comma separated)"), text: $draft.profiles)
                HStack(alignment: .firstTextBaseline) {
                    TextField(l("Env-Dateien (je Zeile)", "Env files (per line)"), text: $draft.envFiles, axis: .vertical)
                    Button(l("Hinzufügen …", "Add…")) { choose(.envFile) }
                }
                Picker(l("Image bauen", "Build image"), selection: $draft.build) {
                    Text(l("Nur fehlende Images", "Missing images only")).tag(TopologyDocument.ComposeBuild.missing)
                    Text(l("Immer bauen", "Always build")).tag(TopologyDocument.ComposeBuild.always)
                    Text(l("Nie bauen", "Never build")).tag(TopologyDocument.ComposeBuild.never)
                }
                .accessibilityIdentifier("workload.compose.build")
            } footer: {
                Text(l("Ohne Optionen wird nur der Pfad geschrieben.", "Without options only the path is written."))
                    .font(.caption).foregroundStyle(palette.muted)
            }
            if let error {
                Text(error.text(l)).font(.callout).foregroundStyle(palette.danger).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(l("Abbrechen", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? l("Hinzufügen", "Add") : l("Übernehmen", "Apply")) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("workload.compose.save")
            }
        }
        .formStyle(.grouped).padding().frame(width: 520)
        .fileImporter(isPresented: $choosing, allowedContentTypes: choice == .file ? [.yaml] : [.item]) { result in
            guard case .success(let url) = result else { return }
            let path = WorkloadText.stackPath(url, in: stackFolder)
            if choice == .file { draft.file = path } else { draft.envFiles += (draft.envFiles.isEmpty ? "" : "\n") + path }
        }
    }

    private func choose(_ next: Choice) {
        choice = next
        choosing = true
    }

    private func submit() {
        do {
            try save(draft.compose)
            dismiss()
        } catch { self.error = NativeMessage(error) }
    }
}
