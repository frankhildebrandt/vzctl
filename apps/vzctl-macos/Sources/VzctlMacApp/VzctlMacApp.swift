import NativeToolsKit
import SupervisorKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct VzctlMacApp: App {
    @State private var connection = Result { try HostResources() }
    @State private var recent = RecentProjects()
    @State private var preferences = NativePreferences()
    @State private var session = SessionDiagnostics()

    var body: some Scene {
        WindowGroup(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "vzctl Native Beta", id: "workspace") {
            Group {
                switch connection {
                case .success(let host): ProjectWindow(host: host)
                case .failure(let error): OfflineWorkspace(issue: DiagnosticIssue(error))
                }
            }
                .environment(recent)
                .environment(preferences)
                .environment(session)
                .environment(\.language, preferences.language)
                .environment(\.locale, Locale(identifier: preferences.language("de-DE", "en-US")))
                .preferredColorScheme(preferences.theme.scheme)
                .tint(preferences.theme.tint)
        }
        .defaultSize(width: 940, height: 600)
        .commands {
            ProjectCommands(l: preferences.language)
            ToolCommands(l: preferences.language)
        }
        WindowGroup(preferences.language("Web-Werkzeuge", "Web tools"), id: "native-web-tools") {
            ToolWindow()
                .environment(\.language, preferences.language)
                .environment(\.locale, Locale(identifier: preferences.language("de-DE", "en-US")))
        }
        .defaultSize(width: 980, height: 500)
        WindowGroup("Demo · edge-dmz", id: "demo") {
            DemoProjectWindow()
                .environment(recent)
                .environment(preferences)
                .environment(session)
                .environment(\.language, preferences.language)
                .environment(\.locale, Locale(identifier: preferences.language("de-DE", "en-US")))
                .preferredColorScheme(preferences.theme.scheme)
                .tint(preferences.theme.tint)
        }
        .defaultSize(width: 940, height: 600)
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

private enum Page: Hashable {
    case dashboard, inventory, project(String), projectVMs(String), networks, containers, images
    case recent, settings, doctor, errors, debug, uplink, topology

    var showsVMs: Bool {
        switch self {
        case .inventory, .projectVMs, .debug: true
        default: false
        }
    }
}

private struct WindowActions {
    let folder: () -> Void
    let navigate: (Page) -> Void
}
private extension FocusedValues {
    @Entry var workspaceActions: WindowActions?
}

private struct ProjectCommands: Commands {
    let l: NativeLanguage
    @FocusedValue(\.workspaceActions) private var actions
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(l("Neues Fenster", "New Window")) { openWindow(id: "workspace") }.keyboardShortcut("n")
            Button(l("Beispielprojekt öffnen", "Open example project")) { openWindow(id: "demo") }
            Button(l("Projektordner öffnen …", "Open Project Folder…")) { actions?.folder() }
                .keyboardShortcut("o").disabled(actions == nil)
        }
        CommandGroup(replacing: .appSettings) {
            Button(l("Einstellungen …", "Settings…")) { actions?.navigate(.settings) }
                .keyboardShortcut(",").disabled(actions == nil)
        }
        CommandMenu(l("Diagnose", "Diagnostics")) {
            Button("Doctor") { actions?.navigate(.doctor) }.disabled(actions == nil)
            Button(l("Fehler dieser Sitzung", "Session errors")) { actions?.navigate(.errors) }.disabled(actions == nil)
        }
    }
}

private struct ProjectWindow: View {
    @Environment(RecentProjects.self) private var recent
    @Environment(\.language) private var l
    @Environment(SessionDiagnostics.self) private var session
    let host: HostResources
    private var client: SupervisorClient { host.client }
    @State private var page: Page = .dashboard
    @State private var model: ProjectWindowModel?
    @Environment(\.controlActiveState) private var activation
    @State private var windowID = UUID()
    @State private var editor: NativeToolSession?
    @State private var pendingNavigation: Destination?
    @State private var terminals = TerminalDock()
    @State private var containerTerminal: ContainerTerminalPreference.Selection?
    @State private var setupIssue: DiagnosticIssue?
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
                .alert(l("Ungespeicherte Änderungen verwerfen?", "Discard unsaved changes?"),
                       isPresented: Binding(get: { pendingNavigation != nil },
                                            set: { if !$0 { pendingNavigation = nil } }),
                       presenting: pendingNavigation) { destination in
                    Button(l("Abbrechen", "Cancel"), role: .cancel) {}
                    Button(l("Verwerfen", "Discard"), role: .destructive) { perform(destination, model: model) }
                } message: { _ in
                    Text(l("Die Änderungen an der Topologie gehen beim Wechsel verloren.",
                           "Leaving this page will discard your topology changes."))
                }
                .navigationTitle(title(model))
                .toolbar {
                    Button(l("Projektordner öffnen", "Open project folder"), systemImage: "folder") { selectingFolder = true }
                    Button(l("Aktualisieren", "Refresh"), systemImage: "arrow.clockwise") {
                        model.refresh()
                        refreshID += 1
                        if page == .images { Task { await host.images.reload() } }
                    }.keyboardShortcut("r")
                    Button(l("Supervisor-Verbindung", "Supervisor connection"), systemImage: "info.circle") { showingStatus.toggle() }
                        .popover(isPresented: $showingStatus) { SupervisorStatusView(client: client) }
                }
                .focusedSceneValue(\.workspaceActions, WindowActions(folder: { selectingFolder = true }, navigate: {
                    navigate($0, model: model, project: model.selectedProject)
                }))
                .fileImporter(isPresented: $selectingFolder, allowedContentTypes: [.folder]) { result in
                    switch result {
                    case .success(let folder):
                        open(folder, model: model)
                    case .failure(let error as CocoaError) where error.code == .userCancelled: break
                    case .failure(let error):
                        let issue = DiagnosticIssue(error)
                        setupIssue = issue
                        session.record(.openProject, issue)
                    }
                }
                .sheet(isPresented: $creatingProject) {
                    CreateProjectView(client: client) { project in
                        navigate(.project(project.id), model: model, project: project)
                        creatingProject = false
                    }
                }
            } else { ProgressView() }
        }
        .frame(minWidth: 700, minHeight: 450)
        .background { TerminalWindowLifetime(dock: terminals) }
        .task {
            if model == nil {
                let windowModel = ProjectWindowModel(api: client)
                windowModel.reportFailure = session.record
                model = windowModel
            }
            model?.start(loadVMs: page.showsVMs)
        }
        .windowDismissBehavior(editor?.topology?.saving == true ? .disabled : .automatic)
        .onChange(of: activation) { _, state in
            if state == .key { editor?.fitTopology() }
        }
        .onDisappear { editor?.close(); model?.close() }
        .alert(l("Projektordner konnte nicht geöffnet werden", "Could not open project folder"),
               isPresented: Binding(get: { setupIssue != nil }, set: { if !$0 { setupIssue = nil } })) {
            Button("OK") { setupIssue = nil }
        } message: { if let setupIssue { Text(l.message(setupIssue.reason)) } }
    }

    private func title(_ model: ProjectWindowModel) -> String {
        switch page {
        case .dashboard: "Dashboard"
        case .recent: l("Zuletzt geöffnet", "Recent projects")
        case .images: "Images"
        case .containers: l("Container", "Containers")
        case .networks: l("Netze", "Networks")
        case .doctor: "Doctor"
        case .settings: l("Einstellungen", "Settings")
        case .errors: l("Fehler dieser Sitzung", "Session errors")
        case .debug: l("Projekt-Debug", "Project debug")
        case .topology: l("Topologie", "Topology")
        case .uplink: "OIDC"
        default: model.selectedProject?.name ?? l("Alle VMs", "All VMs")
        }
    }

    @ViewBuilder private func pageContent(_ model: ProjectWindowModel) -> some View {
        switch page {
        case .dashboard:
            ProjectDashboard(model: model, operations: host.operations, client: client, refreshID: refreshID,
                             create: { creatingProject = true }, open: { selectingFolder = true },
                             select: { navigate(.project($0.id), model: model, project: $0) },
                             showVMs: { navigate(.inventory, model: model) },
                             showNetworks: { navigate(.networks, model: model) },
                             showImages: { navigate(.images, model: model) },
                             didForget: { recent.forget(path: $0) },
                             localOpenedAt: recent.visitDates)
        case .project:
            if let project = model.selectedProject {
                ProjectOperationsView(model: host.operations.operations(for: project, client: client),
                                      refreshID: refreshID).id(project)
            }
        case .inventory, .projectVMs:
            WorkspaceDetail(model: model, terminals: terminals, client: client)
        case .networks: NetworkResourcesView(project: model.selectedProject, client: client).id(refreshID)
        case .containers: ContainerResourcesView(project: model.selectedProject, client: client, terminals: terminals).id(refreshID)
        case .images: ImageResourceView(model: host.images)
        case .topology:
            if let editor {
                if let error = editor.error {
                    ContentUnavailableView(l("Topologie nicht verfügbar", "Topology unavailable"), systemImage: "exclamationmark.triangle",
                                           description: Text(error.text(l)))
                } else {
                    NativeToolView(session: editor, language: l).accessibilityIdentifier("workspace.topology")
                }
            }
        case .recent:
            RecentProjectsView { item in open(URL(fileURLWithPath: item.path, isDirectory: true), model: model) }
        case .settings: HostSettingsView()
        case .errors: ErrorHistoryView()
        case .doctor: DoctorView(client: client, project: model.selectedProject)
        case .debug:
            if let project = model.selectedProject {
                ProjectDebugView(client: client, project: project, vms: model.vms,
                                 inventoryReady: model.inventoryState == .ready).id(project.id)
            }
        case .uplink:
            if let project = model.selectedProject {
                Form { UplinkEditor(scope: .stack(URL(fileURLWithPath: project.path))) }
                    .formStyle(.grouped).id(project.id)
            }
        }
    }

    private func visibleTerminal(_ model: ProjectWindowModel) -> UUID? {
        if (page == .inventory || page == model.selectedProject.map({ .projectVMs($0.id) })), let vm = model.selectedVMID { return terminals.selected(.vm(vm)) }
        if page == .containers, let containerTerminal, containerTerminal.projectID == model.selectedProject?.id {
            return containerTerminal.tabID
        }
        return nil
    }

    private func open(_ folder: URL, model: ProjectWindowModel) {
        model.openProject(folder: folder, loadVMs: false, onOpen: { project in
            navigate(.project(project.id), model: model, project: project)
        }, onError: { setupIssue = DiagnosticIssue($0) })
    }

    private struct Destination {
        let page: Page
        let project: SupervisorProject?
    }

    private func navigate(_ next: Page, model: ProjectWindowModel, project: SupervisorProject? = nil) {
        guard next != page || project != model.selectedProject, editor?.topology?.saving != true else { return }
        let destination = Destination(page: next, project: project)
        guard let editor else { perform(destination, model: model); return }
        editor.checkTopologyChanges { dirty in
            guard editor === self.editor, editor.topology?.saving != true else { return }
            if dirty { pendingNavigation = destination } else { perform(destination, model: model) }
        }
    }

    private func perform(_ destination: Destination, model: ProjectWindowModel) {
        editor?.close()
        editor = nil
        model.selectProject(destination.project, loadVMs: destination.page.showsVMs)
        if destination.page == .topology, let project = destination.project {
            editor = NativeToolSession(project: project, windowID: windowID, client: client)
        }
        if case .project = destination.page, let project = destination.project {
            recent.remember(path: project.path, name: project.name)
        }
        page = destination.page
    }

    private func sidebar(_ model: ProjectWindowModel) -> some View {
        VStack(spacing: 0) {
            Button { navigate(.dashboard, model: model) } label: {
                Label("vzctl", systemImage: "square.grid.2x2")
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dashboard")
            .accessibilityLabel("vzctl – Dashboard")
            .accessibilityIdentifier("workspace.dashboard")
            .disabled(editor?.topology?.saving == true)
            .padding(12)
            Divider()
            projectList(model)
            Divider()
            row(l("Einstellungen", "Settings"), icon: "gearshape", id: "nav.settings", page: .settings,
                model: model, project: model.selectedProject).padding(12)
        }
    }

    private func projectList(_ model: ProjectWindowModel) -> some View {
        List(selection: Binding<Page?>(get: { page }, set: { item in
            guard let item, item != page else { return }
            switch item {
            case .dashboard, .inventory, .recent: navigate(item, model: model)
            case .networks, .containers, .images, .settings, .doctor, .errors, .debug, .uplink, .topology: navigate(item, model: model, project: model.selectedProject)
            case .project(let id), .projectVMs(let id):
                if let project = model.projects.first(where: { $0.id == id }) {
                    navigate(item, model: model, project: project)
                }
            }
        })) {
            row(l("Alle VMs", "All VMs"), icon: "desktopcomputer", id: "workspace.show-vms", page: .inventory, model: model)
            Section(l("Projekte", "Projects")) {
                row(l("Zuletzt geöffnet", "Recent projects"), icon: "clock", id: "nav.recent", page: .recent, model: model)
                ForEach(model.projects) { project in
                    row(project.name, icon: "folder", id: "workspace.project." + project.id,
                        page: .project(project.id), model: model, project: project).help(project.path)
                    if model.selectedProject == project {
                        row(l("Virtuelle Maschinen", "Virtual machines"), icon: "desktopcomputer", id: "workspace.project-vms",
                            page: .projectVMs(project.id), model: model, project: project)
                            .padding(.leading, 14)
                        row(l("Netze", "Networks"), icon: "network", id: "workspace.networks",
                            page: .networks, model: model, project: project).padding(.leading, 14)
                        row(l("Topologie", "Topology"), icon: "point.3.connected.trianglepath.dotted",
                            id: "workspace.topology-nav", page: .topology, model: model, project: project).padding(.leading, 14)
                        row(l("Projekt-Debug", "Project debug"), icon: "ladybug", id: "nav.debug", page: .debug,
                            model: model, project: project).padding(.leading, 14)
                        row("OIDC", icon: "key", id: "nav.uplink", page: .uplink,
                            model: model, project: project).padding(.leading, 14)
                        row(l("Container", "Containers"), icon: "shippingbox", id: "workspace.containers",
                            page: .containers, model: model, project: project).padding(.leading, 14)
                    }
                }
            }
            Section("Host") {
                if model.selectedProject == nil {
                    row(l("Netze", "Networks"), icon: "network", id: "workspace.networks", page: .networks, model: model)
                }
                row("Images", icon: "externaldrive", id: "workspace.images", page: .images, model: model,
                    project: model.selectedProject)
            }
            Section(l("Diagnose", "Diagnostics")) {
                row("Doctor", icon: "stethoscope", id: "nav.doctor", page: .doctor, model: model,
                    project: model.selectedProject)
                row(l("Fehler dieser Sitzung", "Session errors"), icon: "exclamationmark.triangle", id: "nav.errors",
                    page: .errors, model: model, project: model.selectedProject)
            }
        }.listStyle(.sidebar).disabled(editor?.topology?.saving == true)
    }

    private func row(_ title: String, icon: String, id: String, page destination: Page,
                     model: ProjectWindowModel, project: SupervisorProject? = nil) -> some View {
        Button { navigate(destination, model: model, project: project) } label: { Label(title, systemImage: icon) }
            .buttonStyle(.plain).tag(destination).accessibilityIdentifier(id)
    }

}

private struct OfflineWorkspace: View {
    let issue: DiagnosticIssue
    @Environment(\.language) private var l
    @Environment(SessionDiagnostics.self) private var session
    @State private var page: Page = .doctor

    var body: some View {
        NavigationSplitView {
            List {
                Button("Doctor") { page = .doctor }.accessibilityIdentifier("nav.doctor")
                Button(l("Fehler dieser Sitzung", "Session errors")) { page = .errors }.accessibilityIdentifier("nav.errors")
                Button(l("Einstellungen", "Settings")) { page = .settings }.accessibilityIdentifier("nav.settings")
            }
        } detail: {
            switch page {
            case .settings: HostSettingsView()
            case .errors: ErrorHistoryView()
            default: IssueNotice(issue: issue)
            }
        }
        .focusedSceneValue(\.workspaceActions, WindowActions(folder: {}, navigate: { page = $0 }))
        .task { session.record(.connection, issue) }
    }
}

private struct SupervisorStatusView: View {
    let client: SupervisorClient
    @Environment(\.language) private var l
    @Environment(SessionDiagnostics.self) private var session
    @State private var version: String?
    @State private var issue: DiagnosticIssue?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Supervisor").font(.headline)
            if let version { Text(l("Verbunden", "Connected") + " · " + version) }
            else if let issue { IssueNotice(issue: issue) }
            else { Text(l("Verbindung wird geprüft …", "Checking connection…")) }
        }
        .padding()
        .task {
            do { version = try await client.version() }
            catch {
                if !Task.isCancelled {
                    let problem = DiagnosticIssue(error)
                    issue = problem
                    session.record(.connection, problem)
                }
            }
        }
    }
}
