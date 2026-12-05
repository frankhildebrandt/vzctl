import NativeToolsKit
import SupervisorKit
import SwiftUI

/// Containers of the project's Docker VM. The list opens a container; its
/// power and shell actions sit in the title bar while it is open.
struct ContainerPage: View {
    @Environment(\.language) private var l
    let project: SupervisorProject
    let client: SupervisorClient
    let terminals: TerminalDock
    let navigate: ((WorkspacePage) -> Void)?
    @State private var feed = ResourceFeed<ContainerResources>()
    @State private var selectedID: String?
    @State private var inspect = ""
    @State private var inspectError: NativeMessage?
    @State private var inspectRevision = 0
    @State private var showRun = false
    private struct PendingAction: Identifiable {
        let action: ContainerAction
        let container: ProjectContainer
        var id: String { container.id }
    }
    @State private var pending: PendingAction?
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
                        Text(l("Gib einer VM die Rolle „docker“. Danach laufen hier ihre Container.",
                               "Give a VM the “docker” role. Its containers then appear here."))
                    } actions: {
                        if let navigate { Button(l("Topologie öffnen", "Open topology")) { navigate(.topology) } }
                    }.frame(maxHeight: .infinity)
                case .inactive(let state):
                    if state == "stopped" {
                        ContentUnavailableView {
                            Label(l("Docker-VM ist gestoppt", "Docker VM is stopped"), systemImage: "pause.circle")
                        } actions: {
                            if let navigate { Button(l("Zum Betrieb", "Go to operations")) { navigate(.project(project.id)) } }
                        }.frame(maxHeight: .infinity)
                    } else {
                        ContentUnavailableView(l("Docker-VM: \(state)", "Docker VM: \(state)"), systemImage: WorkspaceSymbol.vm)
                    }
                case .running(let vmID): inventory(value, vmID: vmID)
                }
            } else if feed.readError == nil { ProgressView(l("Container laden …", "Loading containers…")).padding() }
            ResourceMessage(error: feed.actionError ?? feed.readError)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .toolbar { pageActions }
        .task { await feed.poll(read) }
        .sheet(isPresented: $showRun) {
            ContainerRunForm { input in
                guard let value = feed.value, case .running = value.host else { return }
                showRun = false
                Task {
                    await feed.perform({ selectedID = try await client.runContainer(input, projectName: value.projectName) }, then: read)
                }
            }
        }
        .sheet(item: $pending) { operation in
            ConfirmationSheet(id: "resources.container.confirm",
                              title: operation.action == .restart ? l("Container neu starten?", "Restart container?") : l("Container stoppen?", "Stop container?"),
                              message: operation.container.names ?? operation.container.id,
                              action: operation.action == .restart ? l("Neu starten", "Restart") : l("Stoppen", "Stop")) {
                run(operation.action, on: operation.container)
            }
        }
    }

    /// The list offers a new container; an open container offers its own actions.
    @ToolbarContentBuilder private var pageActions: some ToolbarContent {
        if let value = feed.value, case .running(let vmID) = value.host {
            ToolbarSpacer(.fixed)
            ToolbarItemGroup {
                if let id = selectedID {
                    if let row = value.container(matching: id) { detailActions(row, vmID: vmID) }
                } else {
                    Button(l("Container erstellen", "Create container"), systemImage: "plus") { showRun = true }
                        .disabled(locked)
                        .help(l("Container erstellen", "Create container"))
                        .accessibilityIdentifier("resources.container.run")
                }
            }
        }
    }

    @ViewBuilder private func detailActions(_ row: ProjectContainer, vmID: String) -> some View {
        Group {
            if row.running {
                Button(l("Stoppen …", "Stop…"), systemImage: "stop.fill") { confirm(.stop, row) }
                    .help(l("Stoppen …", "Stop…"))
                    .accessibilityIdentifier("resources.container.stop." + row.id)
                Button(l("Neu starten …", "Restart…"), systemImage: "arrow.clockwise") { confirm(.restart, row) }
                    .help(l("Neu starten …", "Restart…"))
                    .accessibilityIdentifier("resources.container.restart." + row.id)
            } else {
                Button(l("Starten", "Start"), systemImage: "play.fill") { run(.start, on: row) }
                    .help(l("Starten", "Start"))
                    .accessibilityIdentifier("resources.container.start." + row.id)
            }
        }
        .disabled(locked)
        if let target = terminalTarget(row, vmID: vmID) {
            Button(l("Container-Shell öffnen", "Open container shell"), systemImage: "terminal") { terminals.openContainer(target) }
                .disabled(!row.running || locked)
                .help(l("Container-Shell öffnen", "Open container shell"))
                .accessibilityIdentifier("resources.container.shell")
        }
    }

    @ViewBuilder private func inventory(_ value: ContainerResources, vmID: String) -> some View {
        if let id = selectedID {
            Button(l("Zur Containerliste", "Back to containers"), systemImage: "chevron.left") { selectedID = nil }
                .buttonStyle(.borderless).accessibilityIdentifier("resources.container.back").padding(.horizontal, 20)
            if let row = value.container(matching: id) {
                detail(row, value: value, vmID: vmID)
            } else { ContentUnavailableView(l("Container fehlt", "Container missing"), systemImage: WorkspaceSymbol.container) }
        } else if value.containers.isEmpty {
            ContentUnavailableView(l("Keine Container", "No containers"), systemImage: WorkspaceSymbol.container).frame(maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(spacing: 16) {
                    ForEach(value.groups) { group in
                        WorkspaceListPanel(title: title(of: group.origin)) {
                            ForEach(group.containers) { row in
                                WorkspaceListRow(identifier: "resources.container." + row.id, open: { selectedID = row.id }) {
                                    ContainerRowLabel(container: row)
                                } actions: {
                                    menuItems(row, vmID: vmID)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 20)
            }
        }
    }

    /// Group heading; containers of unknown origin need none.
    private func title(of origin: ContainerGroup.Origin) -> String? {
        switch origin {
        case .stack: l("Aus der Stack-Konfiguration", "From the stack config")
        case .compose(let project): "Compose · " + project
        case .manual: l("Manuell gestartet", "Started manually")
        case .unknown: nil
        }
    }

    private func detail(_ row: ProjectContainer, value: ContainerResources, vmID: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(row.names ?? row.id).font(.title2)
            if let inspectError { ResourceMessage(error: inspectError) }
            else if inspect.isEmpty { ProgressView(l("Details laden …", "Loading details…")) }
            else {
                ScrollView {
                    Text(inspect).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .accessibilityIdentifier("resources.container.inspect")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 8)
        // Tells the window which container shell tab belongs to this page.
        .preference(key: ContainerTerminalPreference.self,
                    value: terminalTarget(row, vmID: vmID).flatMap { target in
                        terminals.selected(.container(target)).map { .init(projectID: project.id, tabID: $0) }
                    })
        .task(id: "\(row.id)/\(inspectRevision)") {
            inspect = ""
            inspectError = nil
            do {
                let text = try await client.inspectContainer(projectName: value.projectName, id: row.id)
                if !Task.isCancelled { inspect = text }
            } catch { if !Task.isCancelled { inspectError = NativeMessage(error) } }
        }
    }

    @ViewBuilder private func menuItems(_ row: ProjectContainer, vmID: String) -> some View {
        Button(l("Öffnen", "Open"), systemImage: WorkspaceSymbol.container) { selectedID = row.id }
        Divider()
        Group {
            if row.running {
                Button(l("Stoppen …", "Stop…"), systemImage: "stop.fill") { confirm(.stop, row) }
                Button(l("Neu starten …", "Restart…"), systemImage: "arrow.clockwise") { confirm(.restart, row) }
            } else {
                Button(l("Starten", "Start"), systemImage: "play.fill") { run(.start, on: row) }
            }
        }
        .disabled(locked)
        if row.running, let target = terminalTarget(row, vmID: vmID) {
            Divider()
            Button(l("Container-Shell öffnen", "Open container shell"), systemImage: "terminal") { terminals.openContainer(target) }
                .disabled(locked)
        }
        Divider()
        Button(l("Container-ID kopieren", "Copy container ID"), systemImage: "doc.on.doc") { ProjectFolder.copy(row.id) }
    }

    private func terminalTarget(_ row: ProjectContainer, vmID: String) -> ContainerTerminalTarget? {
        DockerContainerID(row.id).map { ContainerTerminalTarget(projectID: project.id, vmID: vmID, id: $0) }
    }

    private var containerSummary: String? {
        guard let value = feed.value, case .running(let vm) = value.host else { return nil }
        let running = value.containers.count(where: \.running)
        return vm + " · " + l("\(running) von \(value.containers.count) laufen", "\(running) of \(value.containers.count) running")
    }

    private func confirm(_ action: ContainerAction, _ container: ProjectContainer) {
        pending = PendingAction(action: action, container: container)
    }

    private func run(_ action: ContainerAction, on row: ProjectContainer) {
        guard let value = feed.value, case .running = value.host else { return }
        Task {
            await feed.perform({ try await client.updateContainer(action, projectName: value.projectName, id: row.id) }, then: read)
            inspectRevision += 1
        }
    }
}

/// Name, running dot and the facts docker ps reports for one container.
private struct ContainerRowLabel: View {
    @Environment(\.workspacePalette) private var palette
    let container: ProjectContainer

    var body: some View {
        HStack(spacing: 10) {
            WorkspaceRowSymbol(symbol: WorkspaceSymbol.container)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: container.names ?? container.id).font(.body.weight(.medium)).foregroundStyle(palette.ink)
                Text(verbatim: facts).font(.callout).foregroundStyle(palette.muted)
            }
            Spacer(minLength: 8)
            Image(systemName: container.running ? "circle.fill" : "circle")
                .font(.caption2).foregroundStyle(container.running ? palette.positive : palette.muted)
                .accessibilityHidden(true)
        }
    }

    private var facts: String {
        [container.builtFrom.map { "Dockerfile " + $0 } ?? container.image, container.status ?? container.state, container.ip, container.ports]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
