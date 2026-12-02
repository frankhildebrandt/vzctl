import SupervisorKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct VzctlMacApp: App {
    @State private var connection = Result { try HostResources() }

    var body: some Scene {
        WindowGroup("vzctl Native Beta") {
            switch connection {
            case .success(let host):
                ProjectWindow(host: host)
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

        WindowGroup("Web-Werkzeuge", id: "native-web-tools") {
            ToolWindow()
        }
        .defaultSize(width: 980, height: 500)
    }
}

@MainActor private struct HostResources {
    let client: SupervisorClient
    let images: ImageResourceModel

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
    @State private var model: ProjectWindowModel?
    @State private var setupError: String?
    @State private var selectingFolder = false
    @State private var showingStatus = false
    @State private var resource: Resource?

    var body: some View {
        Group {
            if let model {
                NavigationSplitView {
                    sidebar(model)
                        .navigationSplitViewColumnWidth(min: 190, ideal: 225, max: 300)
                } detail: {
                    switch resource {
                    case .networks: NetworkResourcesView(project: model.selectedProject, client: host.client)
                    case .containers: ContainerResourcesView(project: model.selectedProject, client: host.client)
                    case .images: ImageResourceView(model: host.images)
                    case nil: WorkspaceDetail(model: model)
                    }
                }
                .navigationTitle(resource?.title ?? model.selectedProject?.name ?? "Alle VMs")
                .toolbar {
                    Button("Projektordner öffnen", systemImage: "folder.badge.plus") { selectingFolder = true }
                    if resource == nil {
                        Button("Aktualisieren", systemImage: "arrow.clockwise") { model.refresh() }
                            .keyboardShortcut("r")
                    }
                    Button("Supervisor-Verbindung", systemImage: "info.circle") { showingStatus.toggle() }
                        .popover(isPresented: $showingStatus) {
                            SupervisorStatusView(client: host.client)
                        }
                }
                .focusedSceneValue(\.chooseProjectFolder) { selectingFolder = true }
                .fileImporter(isPresented: $selectingFolder, allowedContentTypes: [.folder]) { result in
                    do {
                        let folder = try result.get()
                        resource = nil
                        model.openProject(folder: folder)
                    } catch let error as CocoaError where error.code == .userCancelled {
                        return
                    } catch {
                        setupError = error.localizedDescription
                    }
                }
            } else {
                ProgressView()
            }
        }
        .frame(minWidth: 650, minHeight: 420)
        .task {
            if model == nil { model = ProjectWindowModel(api: host.client) }
            model?.start()
        }
        .onDisappear { model?.close() }
        .alert("Projektordner konnte nicht geöffnet werden",
               isPresented: Binding(get: { model != nil && setupError != nil },
                                    set: { if !$0 { setupError = nil } })) {
            Button("OK") { setupError = nil }
        } message: { Text(setupError ?? "") }
    }

    private func sidebar(_ model: ProjectWindowModel) -> some View {
        List(selection: Binding<SidebarItem?>(
            get: { resource.map(SidebarItem.resource) ?? model.selectedProject.map { .project($0.id) } ?? .inventory },
            set: { if let item = $0 { select(item, in: model) } }
        )) {
            Button { select(.inventory, in: model) } label: {
                Label("Alle VMs", systemImage: "desktopcomputer")
            }
            .buttonStyle(.plain)
            .tag(SidebarItem.inventory)
            .accessibilityIdentifier("workspace.show-vms")
            Section("Projekte") {
                ForEach(model.projects, id: \.id) { project in
                    Button { select(.project(project.id), in: model) } label: {
                        Label(project.name, systemImage: "folder")
                    }
                    .buttonStyle(.plain)
                    .tag(SidebarItem.project(project.id))
                    .help(project.path)
                    .accessibilityIdentifier("workspace.project." + project.id)
                }
            }
            Section(model.selectedProject?.name ?? "Host") {
                resourceButton(.networks, in: model)
                if model.selectedProject != nil { resourceButton(.containers, in: model) }
                if model.selectedProject == nil { resourceButton(.images, in: model) }
            }
            if model.selectedProject != nil {
                Section("Host") { resourceButton(.images, in: model) }
            }
        }
        .listStyle(.sidebar)
    }

    private func resourceButton(_ page: Resource, in model: ProjectWindowModel) -> some View {
        Button { select(.resource(page), in: model) } label: {
            Label(page.title, systemImage: page.symbol)
        }
        .buttonStyle(.plain)
        .tag(SidebarItem.resource(page))
        .accessibilityIdentifier("workspace." + page.rawValue)
    }

    private func select(_ item: SidebarItem, in model: ProjectWindowModel) {
        switch item {
        case .resource(let page):
            model.selectVM(nil)
            resource = page
        case .inventory:
            resource = nil
            if model.selectedProject != nil { model.selectProject(nil) } else { model.selectVM(nil) }
        case .project(let id):
            guard let project = model.projects.first(where: { $0.id == id }) else { return }
            resource = nil
            if model.selectedProject != project { model.selectProject(project) } else { model.selectVM(nil) }
        }
    }

    private enum SidebarItem: Hashable {
        case inventory
        case project(String)
        case resource(Resource)
    }

    private enum Resource: String {
        case networks, containers, images

        var title: String {
            switch self {
            case .networks: "Netze"
            case .containers: "Container"
            case .images: "Images"
            }
        }

        var symbol: String {
            switch self {
            case .networks: "network"
            case .containers: "shippingbox"
            case .images: "externaldrive"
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
