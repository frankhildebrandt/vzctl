import SupervisorKit
import SwiftUI

/// Images of the Docker engine: pull, delete, and clean up untagged ones.
struct DockerImageList: View {
    @Environment(\.language) private var l
    let projectName: String
    let client: SupervisorClient
    @State private var feed = ResourceFeed<[DockerImage]>()
    @State private var pulling = false
    @State private var pruning = false
    @State private var removing: DockerImage?
    private func read() async throws -> [DockerImage] { try await client.dockerImages(projectName: projectName) }

    var body: some View {
        DockerResourceList(feed: feed, empty: l("Keine Images", "No images"), symbol: WorkspaceSymbol.image) {
            Button(l("Image laden …", "Pull image…"), systemImage: "arrow.down.circle") { pulling = true }
                .accessibilityIdentifier("resources.docker.image.pull")
            Button(l("Aufräumen …", "Clean up…"), systemImage: "wand.and.sparkles") { pruning = true }
                .disabled(!(feed.value ?? []).contains { $0.tag == nil })
                .help(l("Images ohne Namen löschen", "Delete images without a name"))
                .accessibilityIdentifier("resources.docker.image.prune")
        } row: { image in
            WorkspaceListRow(identifier: "resources.docker.image." + image.reference) {
                DockerResourceLabel(symbol: WorkspaceSymbol.image, title: image.reference,
                                    facts: [image.size, image.created, usage(image)])
            } actions: {
                Button(l("Name kopieren", "Copy name"), systemImage: "doc.on.doc") { ProjectFolder.copy(image.reference) }
                Divider()
                Button(l("Löschen …", "Delete…"), systemImage: "trash", role: .destructive) { removing = image }
                    .disabled(image.inUse || feed.busy)
            }
        }
        .task(id: projectName) { await feed.poll(read) }
        .sheet(isPresented: $pulling) {
            DockerNameSheet(id: "resources.docker.image.pull", title: "Image", prompt: "alpine:latest", action: l("Laden", "Pull")) { name in
                perform { try await client.pullDockerImage(name, projectName: projectName) }
            }
        }
        .sheet(isPresented: $pruning) {
            ConfirmationSheet(id: "resources.docker.image.prune.confirm", title: l("Images aufräumen?", "Clean up images?"),
                              message: l("Löscht Images ohne Namen, die kein Container benutzt.",
                                         "Deletes images without a name that no container uses."),
                              action: l("Aufräumen", "Clean up")) {
                perform { try await client.pruneDockerImages(projectName: projectName) }
            }
        }
        .sheet(item: $removing) { image in
            ConfirmationSheet(id: "resources.docker.image.remove.confirm", title: l("Image löschen?", "Delete image?"),
                              message: image.reference, action: l("Löschen", "Delete")) {
                perform { try await client.removeDockerImage(image.reference, projectName: projectName) }
            }
        }
    }

    private func usage(_ image: DockerImage) -> String? {
        switch image.containers {
        case nil: nil
        case 0: l("unbenutzt", "unused")
        case 1: l("1 Container", "1 container")
        case let count?: l("\(count) Container", "\(count) containers")
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task { await feed.perform(action, then: read) }
    }
}
