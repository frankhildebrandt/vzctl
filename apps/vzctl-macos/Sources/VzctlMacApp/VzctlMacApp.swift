import NativeToolsKit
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
    @Environment(\.controlActiveState) private var activation
    @State private var windowID = UUID()
    @State private var editor: NativeToolSession?
    @State private var pendingNavigation: Navigation?
    @State private var selectingFolder = false
    @State private var showingStatus = false

    var body: some View {
        Group {
            if let model {
                NavigationSplitView {
                    sidebar(model)
                        .navigationSplitViewColumnWidth(min: 190, ideal: 225, max: 300)
                } detail: {
                    VStack(alignment: .leading, spacing: 0) {
                        if let project = model.selectedProject, let client {
                            Picker("Projektbereich", selection: Binding(
                                get: { editor != nil },
                                set: { show in
                                    if show && editor == nil {
                                        editor = NativeToolSession(project: project, windowID: windowID, client: client)
                                    } else if !show {
                                        navigate(.inventoryTab, model: model)
                                    }
                                })) {
                                Text("Virtuelle Maschinen").tag(false)
                                Text("Topologie").tag(true)
                            }
                            .disabled(editor?.topology?.saving == true)
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .accessibilityIdentifier("workspace.project-tabs")
                            .padding(8)
                        }
                        if let editor {
                            if let error = editor.error {
                                ContentUnavailableView("Topologie nicht verfügbar", systemImage: "exclamationmark.triangle",
                                                       description: Text(error))
                            } else {
                                NativeToolView(session: editor)
                                    .accessibilityIdentifier("workspace.topology")
                            }
                        } else {
                            WorkspaceDetail(model: model)
                        }
                    }
                    .onChange(of: activation) { _, state in
                        if state == .key { editor?.fitTopology() }
                    }
                }
                .alert("Ungespeicherte Änderungen verwerfen?", isPresented: Binding(
                    get: { pendingNavigation != nil }, set: { if !$0 { pendingNavigation = nil } }
                ), presenting: pendingNavigation) { destination in
                    Button("Abbrechen", role: .cancel) {}
                    Button("Verwerfen", role: .destructive) { perform(destination, model: model) }
                } message: { _ in
                    Text("Die Änderungen an der Topologie gehen beim Wechsel verloren.")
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
                        model.openProject(folder: try result.get()) { project in
                            navigate(.project(project), model: model)
                        }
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
        .windowDismissBehavior(editor?.topology?.saving == true ? .disabled : .automatic)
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
        .onDisappear { editor?.close(); model?.close() }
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
                case .inventory: navigate(.project(nil), model: model)
                case .project(let id):
                    if let project = model.projects.first(where: { $0.id == id }) {
                        navigate(.project(project), model: model)
                    }
                case nil: break
                }
            }
        )) {
            Button { navigate(.project(nil), model: model) } label: {
                Label("Alle VMs", systemImage: "desktopcomputer")
            }
            .buttonStyle(.plain)
            .tag(SidebarItem.inventory)
            .accessibilityIdentifier("workspace.show-vms")
            Section("Projekte") {
                ForEach(model.projects, id: \.id) { project in
                    Button { navigate(.project(project), model: model) } label: {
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
        .disabled(editor?.topology?.saving == true)
    }

    private enum Navigation {
        case project(SupervisorProject?), inventoryTab
    }

    private func navigate(_ destination: Navigation, model: ProjectWindowModel) {
        if case .project(let project) = destination, project == model.selectedProject, editor != nil { return }
        guard let current = editor else { perform(destination, model: model); return }
        current.checkTopologyChanges { dirty in
            guard current === editor, current.topology?.saving != true else { return }
            if dirty { pendingNavigation = destination } else { perform(destination, model: model) }
        }
    }

    private func perform(_ destination: Navigation, model: ProjectWindowModel) {
        editor?.close()
        editor = nil
        switch destination {
        case .project(let project): model.selectProject(project)
        case .inventoryTab: break
        }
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
