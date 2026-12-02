import SupervisorKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct VzctlMacApp: App {
    @State private var connection = Result { try HostResources() }

    var body: some Scene {
        WindowGroup("vzctl Native Beta") {
            switch connection {
            case .success(let host): ProjectWindow(host: host)
            case .failure(let error):
                ContentUnavailableView("Verbindung nicht eingerichtet", systemImage: "externaldrive.badge.exclamationmark",
                                       description: Text(error.localizedDescription))
            }
        }
        .defaultSize(width: 940, height: 600)
        .commands {
            ProjectCommands()
            ToolCommands()
        }
        WindowGroup("Web-Werkzeuge", id: "native-web-tools") { ToolWindow() }
            .defaultSize(width: 980, height: 500)
    }
}

@MainActor private struct HostResources {
    let client: SupervisorClient
    let images: ImageResourceModel
    let operations = ProjectOperationStore()

    init() throws {
        let client = SupervisorClient(endpoint: try SupervisorEndpoint.resolve())
        self.client = client
        images = ImageResourceModel(client: client)
    }
}

private struct FolderCommandKey: FocusedValueKey {
    typealias Value = () -> Void
}

private extension FocusedValues {
    var chooseProjectFolder: (() -> Void)? {
        get { self[FolderCommandKey.self] }
        set { self[FolderCommandKey.self] = newValue }
    }
}

private struct ProjectCommands: Commands {
    @FocusedValue(\.chooseProjectFolder) private var chooseFolder

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Projektordner öffnen …") { chooseFolder?() }
                .keyboardShortcut("o")
                .disabled(chooseFolder == nil)
        }
    }
}

private struct ProjectWindow: View {
    let host: HostResources
    private var client: SupervisorClient { host.client }
    @State private var page: Page = .dashboard
    @State private var model: ProjectWindowModel?
    @State private var terminals = TerminalDock()
    @State private var containerTerminal: ContainerTerminalPreference.Selection?
    @State private var setupError: String?
    @State private var selectingFolder = false
    @State private var creatingProject = false
    @State private var showingStatus = false
    @State private var refreshID = 0

    var body: some View {
        Group {
            if let model {
                NavigationSplitView {
                    sidebar(model)
                        .navigationSplitViewColumnWidth(min: 190, ideal: 225, max: 300)
                } detail: {
                    VStack(spacing: 0) {
                        pageContent(model)
                            .onPreferenceChange(ContainerTerminalPreference.self) { containerTerminal = $0 }
                        // Keep the WK slots outside the page switch. Hiding a tab must
                        // preserve its document, scrollback and existing helper connection.
                        WindowTerminals(dock: terminals, selected: visibleTerminal(model))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .navigationTitle(page.title ?? model.selectedProject?.name ?? "Alle VMs")
                .toolbar {
                    Button("Projektordner öffnen", systemImage: "folder") { selectingFolder = true }
                    Button("Aktualisieren", systemImage: "arrow.clockwise") {
                        model.refresh()
                        refreshID += 1
                        if page == .images { Task { await host.images.reload() } }
                    }.keyboardShortcut("r")
                    Button("Supervisor-Verbindung", systemImage: "info.circle") { showingStatus.toggle() }
                        .popover(isPresented: $showingStatus) { SupervisorStatusView(client: client) }
                }
                .focusedSceneValue(\.chooseProjectFolder) { selectingFolder = true }
                .fileImporter(isPresented: $selectingFolder, allowedContentTypes: [.folder]) { result in
                    switch result {
                    case .success(let folder):
                        model.openProject(folder: folder, loadVMs: false, onOpen: { project in
                            page = .project(project.id)
                        }, onError: { setupError = $0.localizedDescription })
                    case .failure(let error as CocoaError) where error.code == .userCancelled: break
                    case .failure(let error): setupError = error.localizedDescription
                    }
                }
                .sheet(isPresented: $creatingProject) {
                    CreateProjectView(client: client) { project in
                        navigate(.project(project.id), model: model, project: project)
                        creatingProject = false
                    }
                }
            } else if let setupError {
                ContentUnavailableView("Verbindung nicht eingerichtet", systemImage: "externaldrive.badge.exclamationmark",
                                       description: Text(setupError))
            } else { ProgressView() }
        }
        .frame(minWidth: 700, minHeight: 450)
        .background { TerminalWindowLifetime(dock: terminals) }
        .task {
            if model == nil { model = ProjectWindowModel(api: client) }
            model?.start(loadVMs: page.showsVMs)
        }
        .onDisappear { model?.close() }
        .alert("Projektordner konnte nicht geöffnet werden",
               isPresented: Binding(get: { model != nil && setupError != nil },
                                    set: { if !$0 { setupError = nil } })) {
            Button("OK") { setupError = nil }
        } message: { Text(setupError ?? "") }
    }

    @ViewBuilder private func pageContent(_ model: ProjectWindowModel) -> some View {
        switch page {
        case .dashboard:
            ProjectDashboard(model: model, operations: host.operations, client: client, refreshID: refreshID,
                             create: { creatingProject = true }, open: { selectingFolder = true },
                             select: { navigate(.project($0.id), model: model, project: $0) })
        case .project:
            if let project = model.selectedProject {
                ProjectOperationsView(model: host.operations.operations(for: project, client: client),
                                      refreshID: refreshID).id(project)
            }
        case .inventory, .projectVMs:
            WorkspaceDetail(model: model, terminals: terminals)
        case .networks: NetworkResourcesView(project: model.selectedProject, client: client).id(refreshID)
        case .containers: ContainerResourcesView(project: model.selectedProject, client: client, terminals: terminals).id(refreshID)
        case .images: ImageResourceView(model: host.images)
        }
    }

    private func visibleTerminal(_ model: ProjectWindowModel) -> UUID? {
        if page.showsVMs, let vm = model.selectedVMID { return terminals.selected(.vm(vm)) }
        if page == .containers, let containerTerminal, containerTerminal.projectID == model.selectedProject?.id {
            return containerTerminal.tabID
        }
        return nil
    }

    private func navigate(_ next: Page, model: ProjectWindowModel, project: SupervisorProject? = nil) {
        model.selectProject(project, loadVMs: next.showsVMs)
        page = next
    }

    private func sidebar(_ model: ProjectWindowModel) -> some View {
        List(selection: Binding<Page?>(get: { page }, set: { item in
            guard let item, item != page else { return }
            switch item {
            case .dashboard, .inventory: navigate(item, model: model)
            case .networks, .containers, .images: navigate(item, model: model, project: model.selectedProject)
            case .project(let id), .projectVMs(let id):
                if let project = model.projects.first(where: { $0.id == id }) {
                    navigate(item, model: model, project: project)
                }
            }
        })) {
            row("Dashboard", icon: "square.grid.2x2", id: "workspace.dashboard", page: .dashboard, model: model)
            row("Alle VMs", icon: "desktopcomputer", id: "workspace.show-vms", page: .inventory, model: model)
            Section("Projekte") {
                ForEach(model.projects) { project in
                    row(project.name, icon: "folder", id: "workspace.project." + project.id,
                        page: .project(project.id), model: model, project: project).help(project.path)
                    if model.selectedProject == project {
                        row("Virtuelle Maschinen", icon: "desktopcomputer", id: "workspace.project-vms",
                            page: .projectVMs(project.id), model: model, project: project)
                            .padding(.leading, 14)
                        row("Netze", icon: "network", id: "workspace.networks",
                            page: .networks, model: model, project: project).padding(.leading, 14)
                        row("Container", icon: "shippingbox", id: "workspace.containers",
                            page: .containers, model: model, project: project).padding(.leading, 14)
                    }
                }
            }
            Section("Host") {
                if model.selectedProject == nil {
                    row("Netze", icon: "network", id: "workspace.networks", page: .networks, model: model)
                }
                row("Images", icon: "externaldrive", id: "workspace.images", page: .images, model: model,
                    project: model.selectedProject)
            }
        }.listStyle(.sidebar)
    }

    private func row(_ title: String, icon: String, id: String, page destination: Page,
                     model: ProjectWindowModel, project: SupervisorProject? = nil) -> some View {
        Button { navigate(destination, model: model, project: project) } label: { Label(title, systemImage: icon) }
            .buttonStyle(.plain).tag(destination).accessibilityIdentifier(id)
    }

    private enum Page: Hashable {
        case dashboard, inventory, project(String), projectVMs(String), networks, containers, images
        var title: String? {
            switch self {
            case .dashboard: "Dashboard"
            case .networks: "Netze"
            case .containers: "Container"
            case .images: "Images"
            default: nil
            }
        }
        var showsVMs: Bool {
            switch self {
            case .inventory, .projectVMs: true
            default: false
            }
        }
    }
}

private struct SupervisorStatusView: View {
    let client: SupervisorClient
    @State private var status = "Verbindung wird geprüft …"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Supervisor").font(.headline)
            Text(status)
        }
        .padding()
        .task {
            do { status = "Verbunden · " + (try await client.version()) }
            catch { if !Task.isCancelled { status = error.localizedDescription } }
        }
    }
}
