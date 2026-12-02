import SupervisorKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct VzctlMacApp: App {
    @State private var recent = RecentProjects()
    @State private var preferences = NativePreferences()
    @State private var session = SessionDiagnostics()

    var body: some Scene {
        WindowGroup("vzctl Native Beta", id: "workspace") {
            ProjectWindow()
                .environment(recent)
                .environment(preferences)
                .environment(session)
                .environment(\.language, preferences.language)
                .environment(\.locale, Locale(identifier: preferences.language("de-DE", "en-US")))
                .preferredColorScheme(preferences.theme.scheme)
                .tint(preferences.theme.tint)
        }
        .defaultSize(width: 940, height: 600)
        .commands { ProjectCommands(l: preferences.language) }
    }
}

private enum Page: Hashable { case workspace, recent, settings, doctor, errors, debug, uplink }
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
    @Environment(\.language) private var l
    @Environment(RecentProjects.self) private var recent
    @Environment(SessionDiagnostics.self) private var session
    @State private var model: ProjectWindowModel?
    @State private var client: SupervisorClient?
    @State private var setupIssue: DiagnosticIssue?
    @State private var selectingFolder = false
    @State private var showingStatus = false
    @State private var page: Page = .workspace

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List {
                    nav(l("Alle VMs", "All VMs"), "desktopcomputer", "workspace.show-vms",
                        selected: page == .workspace && model?.selectedProject == nil) { model?.selectProject(nil); page = .workspace }
                    Section(l("Projekte", "Projects")) {
                        nav(l("Zuletzt geöffnet", "Recent projects"), "clock", "nav.recent", selected: page == .recent) {
                            navigate(.recent)
                        }
                        ForEach(model?.projects ?? []) { project in
                            nav(project.name, "folder", "workspace.project." + project.id,
                                selected: model?.selectedProject?.id == project.id && page == .workspace) {
                                recent.remember(path: project.path, name: project.name)
                                model?.selectProject(project)
                                page = .workspace
                            }.help(project.path)
                        }
                    }
                    if let project = model?.selectedProject {
                        Section(project.name) {
                            nav(l("Projekt-Debug", "Project debug"), "ladybug", "nav.debug", selected: page == .debug) { navigate(.debug) }
                            nav("OIDC", "key", "nav.uplink", selected: page == .uplink) { navigate(.uplink) }
                        }
                    }
                    Section(l("Diagnose", "Diagnostics")) {
                        nav("Doctor", "stethoscope", "nav.doctor", selected: page == .doctor) { navigate(.doctor) }
                        nav(l("Fehler dieser Sitzung", "Session errors"), "exclamationmark.triangle", "nav.errors",
                            selected: page == .errors) { navigate(.errors) }
                    }
                }
                .listStyle(.sidebar)
                Divider()
                nav(l("Einstellungen", "Settings"), "gearshape", "nav.settings", selected: page == .settings) { navigate(.settings) }
                    .padding(12)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 225, max: 300)
        } detail: {
            detail
        }
        .navigationTitle(windowTitle)
        .toolbar {
            Button(l("Projektordner öffnen", "Open project folder"), systemImage: "folder.badge.plus") { selectingFolder = true }
                .disabled(model == nil)
            if page == .workspace {
                Button(l("Aktualisieren", "Refresh"), systemImage: "arrow.clockwise") { model?.refresh() }.keyboardShortcut("r")
            }
            Button(l("Supervisor-Verbindung", "Supervisor connection"), systemImage: "info.circle") { showingStatus.toggle() }
                .popover(isPresented: $showingStatus) { if let client { SupervisorStatusView(client: client) } }
                .disabled(client == nil)
        }
        .frame(minWidth: 650, minHeight: 420)
        .focusedSceneValue(\.workspaceActions, WindowActions(folder: { selectingFolder = true }, navigate: navigate))
        .fileImporter(isPresented: $selectingFolder, allowedContentTypes: [.folder]) { result in
            do {
                let folder = try result.get()
                openFolder(folder)
            } catch let error as CocoaError where error.code == .userCancelled { return }
            catch {
                setupIssue = DiagnosticIssue(error)
                session.record(.openProject, DiagnosticIssue(error))
            }
        }
        .task {
            do {
                if model == nil {
                    let client = SupervisorClient(endpoint: try SupervisorEndpoint.resolve())
                    self.client = client
                    let model = ProjectWindowModel(api: client)
                    model.reportFailure = session.record
                    self.model = model
                }
                model?.start()
            } catch {
                let issue = DiagnosticIssue(error)
                setupIssue = issue
                session.record(.connection, issue)
            }
        }
        .alert(l("Projektordner konnte nicht geöffnet werden", "Could not open project folder"),
               isPresented: Binding(get: { model != nil && setupIssue != nil },
                                    set: { if !$0 { setupIssue = nil } })) {
            Button("OK") { setupIssue = nil }
        } message: { if let setupIssue { Text(l.message(setupIssue.reason)) } }
        .onDisappear { model?.close() }
    }

    private var windowTitle: String {
        switch page {
        case .workspace: model?.selectedProject?.name ?? l("Alle VMs", "All VMs")
        case .recent: l("Zuletzt geöffnet", "Recent projects")
        case .doctor: "Doctor"
        case .settings: l("Einstellungen", "Settings")
        case .errors: l("Fehler dieser Sitzung", "Session errors")
        case .debug: l("Projekt-Debug", "Project debug")
        case .uplink: "OIDC · " + (model?.selectedProject?.name ?? "")
        }
    }

    @ViewBuilder private var detail: some View {
        switch page {
        case .recent:
            RecentProjectsView { project in
                openFolder(URL(fileURLWithPath: project.path, isDirectory: true), name: project.name)
            }
        case .settings: HostSettingsView()
        case .errors: ErrorHistoryView()
        case .doctor:
            if let client { DoctorView(client: client, project: model?.selectedProject) }
            else { connectionState }
        case .debug:
            if let model, let client, let project = model.selectedProject {
                ProjectDebugView(client: client, project: project, vms: model.vms, inventoryReady: model.inventoryState == .ready)
                    .id(project.id)
            }
        case .uplink:
            if let project = model?.selectedProject {
                Form { UplinkEditor(scope: .stack(URL(fileURLWithPath: project.path))) }.formStyle(.grouped).id(project.id)
            }
        case .workspace:
            if let model { WorkspaceDetail(model: model) }
            else { connectionState }
        }
    }

    @ViewBuilder private var connectionState: some View {
        if let setupIssue { IssueNotice(issue: setupIssue) } else { ProgressView() }
    }

    private func openFolder(_ folder: URL, name: String? = nil) {
        page = .workspace
        model?.openProject(folder: folder) { project in
            recent.remember(path: folder.path, name: name ?? project.name)
        }
    }

    private func navigate(_ target: Page) {
        if target != .workspace { model?.selectVM(nil) }
        page = target
    }

    private func nav(_ title: String, _ image: String, _ id: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: image).frame(maxWidth: .infinity, alignment: .leading)
                .padding(4).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(selected ? AnyShapeStyle(.selection.opacity(0.35)) : AnyShapeStyle(.clear),
                    in: RoundedRectangle(cornerRadius: 5))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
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
