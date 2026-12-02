import SupervisorKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct VzctlMacApp: App {
    var body: some Scene {
        WindowGroup("vzctl Native Beta") {
            ProjectWindow()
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
    @State private var model: ProjectWindowModel?
    @State private var client: SupervisorClient?
    @State private var setupError: String?
    @State private var selectingFolder = false
    @State private var showingStatus = false

    var body: some View {
        Group {
            if let model {
                NavigationSplitView {
                    sidebar(model)
                        .navigationSplitViewColumnWidth(min: 190, ideal: 225, max: 300)
                } detail: {
                    WorkspaceDetail(model: model)
                }
                .navigationTitle(model.selectedProject?.name ?? "Alle VMs")
                .toolbar {
                    Button("Projektordner öffnen", systemImage: "folder.badge.plus") { selectingFolder = true }
                    Button("Aktualisieren", systemImage: "arrow.clockwise") { model.refresh() }
                        .keyboardShortcut("r")
                    Button("Supervisor-Verbindung", systemImage: "info.circle") { showingStatus.toggle() }
                        .popover(isPresented: $showingStatus) {
                            if let client { SupervisorStatusView(client: client) }
                        }
                }
                .focusedSceneValue(\.chooseProjectFolder) { selectingFolder = true }
                .fileImporter(isPresented: $selectingFolder, allowedContentTypes: [.folder]) { result in
                    do {
                        model.openProject(folder: try result.get())
                    } catch let error as CocoaError where error.code == .userCancelled {
                        return
                    } catch {
                        setupError = error.localizedDescription
                    }
                }
            } else if let setupError {
                ContentUnavailableView("Verbindung nicht eingerichtet", systemImage: "externaldrive.badge.exclamationmark",
                                       description: Text(setupError))
            } else {
                ProgressView()
            }
        }
        .frame(minWidth: 650, minHeight: 420)
        .task {
            guard model == nil else { return }
            do {
                let client = SupervisorClient(endpoint: try SupervisorEndpoint.resolve())
                self.client = client
                let model = ProjectWindowModel(api: client)
                self.model = model
                model.start()
            } catch {
                setupError = error.localizedDescription
            }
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
            get: { model.selectedProject.map { SidebarItem.project($0.id) } ?? .inventory },
            set: { item in
                switch item {
                case .inventory: model.selectProject(nil)
                case .project(let id):
                    if let project = model.projects.first(where: { $0.id == id }) {
                        model.selectProject(project)
                    }
                case nil: break
                }
            }
        )) {
            Button { model.selectProject(nil) } label: {
                Label("Alle VMs", systemImage: "desktopcomputer")
            }
            .buttonStyle(.plain)
            .tag(SidebarItem.inventory)
            .accessibilityIdentifier("workspace.show-vms")
            Section("Projekte") {
                ForEach(model.projects, id: \.id) { project in
                    Button { model.selectProject(project) } label: {
                        Label(project.name, systemImage: "folder")
                    }
                    .buttonStyle(.plain)
                    .tag(SidebarItem.project(project.id))
                    .help(project.path)
                    .accessibilityIdentifier("workspace.project." + project.id)
                }
            }
        }
        .listStyle(.sidebar)
    }

    private enum SidebarItem: Hashable {
        case inventory
        case project(String)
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
