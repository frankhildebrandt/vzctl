import SupervisorKit
import SwiftUI

/// Volumes of the Docker engine. Deleting one deletes its data, so there is
/// no bulk clean-up.
struct DockerVolumeList: View {
    @Environment(\.language) private var l
    let projectName: String
    let client: SupervisorClient
    @State private var feed = ResourceFeed<[DockerVolume]>()
    @State private var creating = false
    @State private var removing: DockerVolume?
    private let symbol = "externaldrive"
    private func read() async throws -> [DockerVolume] { try await client.dockerVolumes(projectName: projectName) }

    var body: some View {
        DockerResourceList(feed: feed, empty: l("Keine Volumes", "No volumes"), symbol: symbol) {
            Button(l("Volume anlegen …", "Create volume…"), systemImage: "plus") { creating = true }
                .accessibilityIdentifier("resources.docker.volume.create")
        } row: { volume in
            WorkspaceListRow(identifier: "resources.docker.volume." + volume.name) {
                DockerResourceLabel(symbol: symbol, title: volume.name, facts: [volume.size, usage(volume)])
            } actions: {
                Button(l("Name kopieren", "Copy name"), systemImage: "doc.on.doc") { ProjectFolder.copy(volume.name) }
                Divider()
                Button(l("Löschen …", "Delete…"), systemImage: "trash", role: .destructive) { removing = volume }
                    .disabled(volume.inUse || feed.busy)
            }
        }
        .task(id: projectName) { await feed.poll(read) }
        .sheet(isPresented: $creating) {
            DockerNameSheet(id: "resources.docker.volume.create", title: "Name", prompt: "postgres-data", action: l("Anlegen", "Create")) { name in
                perform { try await client.createDockerVolume(name, projectName: projectName) }
            }
        }
        .sheet(item: $removing) { volume in
            ConfirmationSheet(id: "resources.docker.volume.remove.confirm", title: l("Volume löschen?", "Delete volume?"),
                              message: volume.name + "\n" + l("Alle Daten darin gehen verloren.", "All data in it is lost."),
                              action: l("Löschen", "Delete")) {
                perform { try await client.removeDockerVolume(volume.name, projectName: projectName) }
            }
        }
    }

    private func usage(_ volume: DockerVolume) -> String {
        volume.usedBy.isEmpty ? l("unbenutzt", "unused") : l("benutzt von ", "used by ") + volume.usedBy.joined(separator: ", ")
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task { await feed.perform(action, then: read) }
    }
}
