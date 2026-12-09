import SupervisorKit
import SwiftUI
import UniformTypeIdentifiers

/// Adds or edits a container in `vms.<vm>.containers`: an image or a
/// Dockerfile build, plus ports, environment, volumes and restart policy.
struct ContainerDeclarationSheet: View {
    let stackFolder: String
    let isNew: Bool
    /// Applies the container to the topology draft; a thrown message stays in the sheet.
    let save: (TopologyDocument.Container) throws -> Void
    @State var draft: ContainerDraft
    @State private var error: NativeMessage?
    @State private var choosingContext = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $draft.name, prompt: Text("api"))
                    .accessibilityIdentifier("workload.container.name")
                Picker(l("Quelle", "Source"), selection: $draft.source) {
                    Text("Image").tag(ContainerDraft.Source.image)
                    Text("Dockerfile").tag(ContainerDraft.Source.dockerfile)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("workload.container.source")
                switch draft.source {
                case .image:
                    TextField("Image", text: $draft.image, prompt: Text("nginx:alpine"))
                        .accessibilityIdentifier("workload.container.image")
                case .dockerfile: buildFields
                }
            }
            Section {
                TextField(l("Ports (je Zeile, z. B. 8080:80)", "Ports (per line, e.g. 8080:80)"), text: $draft.ports, axis: .vertical)
                TextField(l("Umgebung (KEY=VALUE je Zeile)", "Environment (KEY=VALUE per line)"), text: $draft.env, axis: .vertical)
                TextField(l("Volumes (je Zeile, host:container)", "Volumes (per line, host:container)"), text: $draft.volumes, axis: .vertical)
                Picker(l("Neustart", "Restart"), selection: $draft.restart) {
                    Text(l("Standard", "Default")).tag("")
                    ForEach(["no", "always", "on-failure", "unless-stopped"], id: \.self) { Text($0).tag($0) }
                    if !["", "no", "always", "on-failure", "unless-stopped"].contains(draft.restart) { Text(draft.restart).tag(draft.restart) }
                }
            }
            if let error {
                Text(error.text(l)).font(.callout).foregroundStyle(palette.danger).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(l("Abbrechen", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? l("Hinzufügen", "Add") : l("Übernehmen", "Apply")) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("workload.container.save")
            }
        }
        .formStyle(.grouped).padding().frame(width: 520)
        .fileImporter(isPresented: $choosingContext, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { draft.context = WorkloadText.stackPath(url, in: stackFolder) }
        }
    }

    @ViewBuilder private var buildFields: some View {
        HStack {
            TextField(l("Build-Kontext", "Build context"), text: $draft.context, prompt: Text("build/api"))
                .accessibilityIdentifier("workload.container.context")
            Button(l("Wählen …", "Choose…")) { choosingContext = true }
        }
        TextField("Dockerfile", text: $draft.dockerfile, prompt: Text("Dockerfile"))
        TextField(l("Target (optional)", "Target (optional)"), text: $draft.target)
        TextField(l("Build-Args (KEY=VALUE je Zeile)", "Build args (KEY=VALUE per line)"), text: $draft.buildArgs, axis: .vertical)
    }

    private func submit() {
        do {
            try save(try draft.container())
            dismiss()
        } catch { self.error = NativeMessage(error) }
    }
}
