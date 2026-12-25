import NativeToolsKit
import SupervisorKit
import SwiftUI

/// The containers of one running Docker VM, grouped by origin. A row opens
/// its `docker inspect`; stop and restart need a confirmation. While a
/// container is open, its actions sit in the title bar.
struct ContainerInventory: View {
    @Environment(\.language) private var l
    let resources: ContainerResources
    let vmID: String
    /// Groups container shells in the terminal dock: a project ID or `default`.
    let scopeID: String
    let client: SupervisorClient
    let terminals: TerminalDock
    let locked: Bool
    @Binding var selectedID: String?
    /// Runs a container action, then reloads the page.
    let perform: @MainActor (@escaping @MainActor () async throws -> Void) async -> Void
    @State private var inspect = ""
    @State private var inspectError: NativeMessage?
    @State private var inspectRevision = 0
    private struct PendingAction: Identifiable {
        let action: ContainerAction
        let container: ProjectContainer
        var id: String { container.id }
    }
    @State private var pending: PendingAction?

    var body: some View {
        Group {
            if let id = selectedID {
                Button(l("Zur Containerliste", "Back to containers"), systemImage: "chevron.left") { selectedID = nil }
                    .buttonStyle(.borderless).accessibilityIdentifier("resources.container.back").padding(.horizontal, 20)
                if let row = resources.container(matching: id) {
                    detail(row)
                } else { ContentUnavailableView(l("Container fehlt", "Container missing"), systemImage: WorkspaceSymbol.container) }
            } else if resources.containers.isEmpty {
                ContentUnavailableView(l("Keine Container", "No containers"), systemImage: WorkspaceSymbol.container).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list
            }
        }
        .toolbar { openActions }
        .sheet(item: $pending) { operation in
            ConfirmationSheet(id: "resources.container.confirm",
                              title: operation.action == .restart ? l("Container neu starten?", "Restart container?") : l("Container stoppen?", "Stop container?"),
                              message: operation.container.names ?? operation.container.id,
                              action: operation.action == .restart ? l("Neu starten", "Restart") : l("Stoppen", "Stop")) {
                run(operation.action, on: operation.container)
            }
        }
    }

    private var list: some View {
        ScrollView {
            VStack(spacing: 16) {
                ForEach(resources.groups) { group in
                    WorkspaceListPanel(title: title(of: group.origin)) {
                        ForEach(group.containers) { row in
                            WorkspaceListRow(identifier: "resources.container." + row.id, open: { selectedID = row.id }) {
                                ContainerRowLabel(container: row)
                            } actions: {
                                menuItems(row)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 20).padding(.bottom, 20)
        }
    }

    /// The open container's actions.
    @ToolbarContentBuilder private var openActions: some ToolbarContent {
        if let id = selectedID, let row = resources.container(matching: id) {
            ToolbarSpacer(.fixed)
            ToolbarItemGroup { detailActions(row) }
        }
    }

    @ViewBuilder private func detailActions(_ row: ProjectContainer) -> some View {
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
        if let target = terminalTarget(row) {
            Button(l("Container-Shell öffnen", "Open container shell"), systemImage: "terminal") { terminals.openContainer(target) }
                .disabled(!row.running || locked)
                .help(l("Container-Shell öffnen", "Open container shell"))
                .accessibilityIdentifier("resources.container.shell")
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

    private func detail(_ row: ProjectContainer) -> some View {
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
                    value: terminalTarget(row).flatMap { target in
                        terminals.selected(.container(target)).map { .init(projectID: scopeID, tabID: $0) }
                    })
        .onChange(of: row.id) { inspect = ""; inspectError = nil }
        .polling(id: "\(row.id)/\(inspectRevision)") {
            do {
                let text = try await client.inspectContainer(projectName: resources.projectName, id: row.id)
                if !Task.isCancelled { inspect = text; inspectError = nil }
            } catch { if !Task.isCancelled { inspectError = NativeMessage(error) } }
        }
    }

    @ViewBuilder private func menuItems(_ row: ProjectContainer) -> some View {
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
        if row.running, let target = terminalTarget(row) {
            Divider()
            Button(l("Container-Shell öffnen", "Open container shell"), systemImage: "terminal") { terminals.openContainer(target) }
                .disabled(locked)
        }
        Divider()
        Button(l("Container-ID kopieren", "Copy container ID"), systemImage: "doc.on.doc") { ProjectFolder.copy(row.id) }
    }

    private func terminalTarget(_ row: ProjectContainer) -> ContainerTerminalTarget? {
        DockerContainerID(row.id).map { ContainerTerminalTarget(projectID: scopeID, vmID: vmID, id: $0) }
    }

    private func confirm(_ action: ContainerAction, _ container: ProjectContainer) {
        pending = PendingAction(action: action, container: container)
    }

    private func run(_ action: ContainerAction, on row: ProjectContainer) {
        let project = resources.projectName
        Task {
            await perform { try await client.updateContainer(action, projectName: project, id: row.id) }
            inspectRevision += 1
        }
    }
}

extension ContainerResources {
    /// `vm · n of m running`, for page headers.
    func summary(vm: String, _ l: NativeLanguage) -> String {
        let running = containers.count(where: \.running)
        return vm + " · " + l("\(running) von \(containers.count) laufen", "\(running) of \(containers.count) running")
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
