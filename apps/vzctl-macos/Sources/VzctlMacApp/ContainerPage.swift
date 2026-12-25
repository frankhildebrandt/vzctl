import SupervisorKit
import SwiftUI

/// Containers of the project's Docker VM. The list opens a container; its
/// power and shell actions sit in the title bar while it is open.
struct ContainerPage: View {
    @Environment(\.language) private var l
    let project: SupervisorProject
    let client: SupervisorClient
    let terminals: TerminalDock
    let refreshID: Int
    let navigate: ((WorkspacePage) -> Void)?
    @State private var feed = ResourceFeed<ContainerResources>()
    @State private var selectedID: String?
    @State private var showRun = false
    private func read() async throws -> ContainerResources { try await client.containerResources(project: project) }
    private var locked: Bool { feed.busy || feed.readError != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: l("Container", "Containers"), symbol: WorkspaceSymbol.container, detail: containerSummary)
            if let value = feed.value {
                switch value.host {
                case .missing:
                    ContentUnavailableView {
                        Label(l("Keine Docker-VM", "No Docker VM"), systemImage: WorkspaceSymbol.container)
                    } description: {
                        Text(l("Gib einer VM die Rolle „docker“. Ohne eigene Docker-VM laufen Container in der Default-Docker-VM.",
                               "Give a VM the “docker” role. Without one, containers run in the default Docker VM."))
                    } actions: {
                        if let navigate {
                            Button(l("Topologie öffnen", "Open topology")) { navigate(.topology) }
                            Button(l("Default-Docker öffnen", "Open default Docker")) { navigate(.defaultDocker) }
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                case .inactive(let state):
                    if state == "stopped" {
                        ContentUnavailableView {
                            Label(l("Docker-VM ist gestoppt", "Docker VM is stopped"), systemImage: "pause.circle")
                        } actions: {
                            if let navigate { Button(l("Zum Betrieb", "Go to operations")) { navigate(.project(project.id)) } }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView(l("Docker-VM: \(state)", "Docker VM: \(state)"), systemImage: WorkspaceSymbol.vm)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .running(let vmID):
                    ContainerInventory(resources: value, vmID: vmID, scopeID: project.id, client: client,
                                       terminals: terminals, locked: locked, selectedID: $selectedID) { action in
                        await feed.perform(action, then: read)
                    }
                }
            } else if feed.readError == nil { ProgressView(l("Container laden …", "Loading containers…")).padding() }
            ResourceMessage(error: feed.actionError ?? feed.readError)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .toolbar { pageActions }
        .task(id: refreshID) { await feed.poll(read) }
        .sheet(isPresented: $showRun) {
            ContainerRunForm { input in
                guard let value = feed.value, case .running = value.host else { return }
                showRun = false
                Task {
                    await feed.perform({ selectedID = try await client.runContainer(input, projectName: value.projectName) }, then: read)
                }
            }
        }
    }

    /// The list offers a new container; an open container brings its own actions.
    @ToolbarContentBuilder private var pageActions: some ToolbarContent {
        if selectedID == nil, let value = feed.value, case .running = value.host {
            ToolbarSpacer(.fixed)
            ToolbarItemGroup {
                Button(l("Container erstellen", "Create container"), systemImage: "plus") { showRun = true }
                    .disabled(locked)
                    .help(l("Container erstellen", "Create container"))
                    .accessibilityIdentifier("resources.container.run")
            }
        }
    }

    private var containerSummary: String? {
        guard let value = feed.value, case .running(let vm) = value.host else { return nil }
        return value.summary(vm: vm, l)
    }
}
