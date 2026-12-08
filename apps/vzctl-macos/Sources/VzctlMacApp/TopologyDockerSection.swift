import SupervisorKit
import SwiftUI

/// Compose files and declared containers of a docker-role VM. Edits change
/// the topology draft; saving writes hypernetwork.config.yaml, apply runs them.
struct TopologyDockerSection: View {
    private enum Editing: Identifiable {
        case container(TopologyDocument.Container?)
        case compose(TopologyDocument.ComposeFile?)
        var id: String {
            switch self {
            case .container(let value): "container:" + (value?.name ?? "")
            case .compose(let value): "compose:" + (value?.file ?? "")
            }
        }
    }

    let model: TopologyEditorModel
    let vm: TopologyDocument.VM
    @State private var editing: Editing?
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        Section {
            ForEach(vm.composeFiles) { compose in
                row(compose.file, detail: composeDetail(compose), edit: .compose(compose)) {
                    model.requestRemoval(.composeFile(vm: vm.name, file: compose.file))
                }
            }
            Button(l("Compose-Datei hinzufügen …", "Add Compose file…"), systemImage: "plus") { editing = .compose(nil) }
                .disabled(!model.canEdit || !vm.isDocker)
                .accessibilityIdentifier("topology.compose.add")
        } header: { Text("Docker Compose") }
        Section {
            ForEach(vm.containers) { container in
                row(container.name, detail: containerDetail(container), edit: .container(container)) {
                    model.requestRemoval(.container(vm: vm.name, name: container.name))
                }
            }
            Button(l("Container hinzufügen …", "Add container…"), systemImage: "plus") { editing = .container(nil) }
                .disabled(!model.canEdit || !vm.isDocker)
                .accessibilityIdentifier("topology.container.add")
        } header: { Text("Container") } footer: {
            Text(l("Läuft nach Speichern und Apply.", "Runs after saving and apply."))
                .font(.caption).foregroundStyle(palette.muted)
        }
        .sheet(item: $editing) { sheet($0) }
    }

    private func row(_ title: String, detail: String, edit: Editing, remove: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.monospaced()).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(palette.muted).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button(l("Bearbeiten", "Edit"), systemImage: "pencil") { editing = edit }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
            Button(l("Entfernen …", "Remove…"), systemImage: "minus.circle", action: remove)
                .labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        .disabled(!model.canEdit)
        .help(detail)
    }

    private func containerDetail(_ container: TopologyDocument.Container) -> String {
        let source = container.build.map { "Dockerfile · " + $0.context } ?? container.image ?? "–"
        return ([source] + container.ports).joined(separator: " · ")
    }

    private func composeDetail(_ compose: TopologyDocument.ComposeFile) -> String {
        var parts = [compose.projectName(vm: vm.name)]
        if !compose.profiles.isEmpty { parts.append(l("Profile ", "Profiles ") + compose.profiles.joined(separator: ", ")) }
        if compose.build != .missing { parts.append("build " + compose.build.rawValue) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func sheet(_ editing: Editing) -> some View {
        let folder = model.project.path
        let name = vm.name
        switch editing {
        case .container(let current):
            ContainerDeclarationSheet(stackFolder: folder, isNew: current == nil, save: { container in
                try model.edit { try $0.setContainer(container, on: name, replacing: current?.name) }
            }, draft: current.map(ContainerDraft.init) ?? ContainerDraft())
        case .compose(let current):
            ComposeDeclarationSheet(stackFolder: folder, isNew: current == nil, save: { compose in
                try model.edit { try $0.setComposeFile(compose, on: name, replacing: current?.file) }
            }, draft: current.map(ComposeDraft.init) ?? ComposeDraft())
        }
    }
}
