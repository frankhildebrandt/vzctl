import SupervisorKit
import SwiftUI

/// Containers, images and volumes of one running Docker VM.
struct DockerInventory: View {
    @Environment(\.language) private var l
    let resources: ContainerResources
    let vmID: String
    let scopeID: String
    let client: SupervisorClient
    let terminals: TerminalDock
    let locked: Bool
    @Binding var selectedID: String?
    /// Runs a container action, then reloads the page.
    let perform: @MainActor (@escaping @MainActor () async throws -> Void) async -> Void
    private enum Section { case containers, images, volumes }
    @State private var section = Section.containers

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if selectedID == nil {
                Picker(l("Bereich", "Section"), selection: $section) {
                    Text(l("Container", "Containers")).tag(Section.containers)
                    Text("Images").tag(Section.images)
                    Text("Volumes").tag(Section.volumes)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().padding(.horizontal, 20)
                .accessibilityIdentifier("resources.docker.section")
            }
            switch section {
            case .containers:
                ContainerInventory(resources: resources, vmID: vmID, scopeID: scopeID, client: client, terminals: terminals,
                                   locked: locked, selectedID: $selectedID, perform: perform)
            case .images: DockerImageList(projectName: resources.projectName, client: client)
            case .volumes: DockerVolumeList(projectName: resources.projectName, client: client)
            }
        }
        // A container created from here opens at once.
        .onChange(of: selectedID) { if selectedID != nil { section = .containers } }
    }
}

/// Header, list and messages shared by images and volumes.
struct DockerResourceList<Row: Identifiable & Sendable, Header: View, Content: View>: View {
    @Environment(\.language) private var l
    let feed: ResourceFeed<[Row]>
    let empty: String
    let symbol: String
    @ViewBuilder let header: Header
    @ViewBuilder let row: (Row) -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                header
                if feed.busy { ProgressView().controlSize(.small) }
            }
            .disabled(feed.busy || feed.value == nil).padding(.horizontal, 20)
            ResourceMessage(error: feed.actionError ?? feed.readError)
            if let rows = feed.value {
                if rows.isEmpty {
                    ContentUnavailableView(empty, systemImage: symbol).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        WorkspaceListPanel { ForEach(rows) { row($0) } }.padding(.horizontal, 20).padding(.bottom, 20)
                    }
                }
            } else if feed.readError == nil { ProgressView(l("Laden …", "Loading…")).padding(.horizontal, 20) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Name and facts of an image or volume.
struct DockerResourceLabel: View {
    @Environment(\.workspacePalette) private var palette
    let symbol: String
    let title: String
    let facts: [String?]

    var body: some View {
        HStack(spacing: 10) {
            WorkspaceRowSymbol(symbol: symbol)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).font(.body.weight(.medium)).foregroundStyle(palette.ink)
                    .lineLimit(1).truncationMode(.middle).help(title)
                Text(verbatim: facts.compactMap { $0 }.joined(separator: " · ")).font(.callout).foregroundStyle(palette.muted)
            }
        }
    }
}

/// Asks for one name, e.g. of an image or a volume.
struct DockerNameSheet: View {
    @Environment(\.language) private var l
    @Environment(\.dismiss) private var dismiss
    let id: String
    let title: String
    let prompt: String
    let action: String
    let submit: (String) -> Void
    @State private var name = ""
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            TextField(title, text: $name, prompt: Text(prompt)).accessibilityIdentifier(id + ".name")
            HStack {
                Spacer()
                Button(l("Abbrechen", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action) { dismiss(); submit(trimmed) }
                    .keyboardShortcut(.defaultAction).disabled(trimmed.isEmpty)
                    .accessibilityIdentifier(id + ".submit")
            }
        }
        .formStyle(.grouped).padding().frame(width: 460)
    }
}
