import NativeToolsKit
import SupervisorKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct VzctlMacApp: App {
    @NSApplicationDelegateAdaptor(TopologyQuitDelegate.self) private var quitDelegate
    @State private var connection = Result { try HostResources() }
    @State private var recent = RecentProjects()
    @State private var preferences = NativePreferences()
    @State private var session = SessionDiagnostics()
    @State private var router = WorkspaceRouter()
    @StateObject private var updates = AppUpdates()
    @AppStorage(ShellPreference.menuBar) private var menuBar = true

    /// The status item reports its visibility on every update. Storing an unchanged
    /// value would invalidate the app again and spin the main thread.
    private var menuBarInserted: Binding<Bool> {
        Binding(get: { menuBar }, set: { if $0 != menuBar { menuBar = $0 } })
    }

    private var monitor: HostMonitor? { (try? connection.get())?.monitor }

    var body: some Scene {
        WindowGroup(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "vzctl Native Beta", id: "workspace") {
            Group {
                switch connection {
                case .success(let host): ProjectWindow(host: host, router: router, quitDelegate: quitDelegate)
                case .failure(let error): OfflineWorkspace(issue: DiagnosticIssue(error))
                }
            }
                .environment(recent)
                .environment(preferences)
                .environment(session)
                .environmentObject(updates)
                .environment(\.language, preferences.language)
                .environment(\.locale, preferences.language.locale)
                .workspaceAppearance(preferences.theme)
        }
        .defaultSize(width: 1100, height: 730)
        .commands {
            WorkspaceCommands(l: preferences.language, recent: recent, router: router)
            CommandGroup(after: .appInfo) {
                if updates.isConfigured {
                    Button(preferences.language("Nach Updates suchen …", "Check for Updates…")) {
                        updates.check()
                    }.disabled(!updates.canCheck)
                }
            }
        }
        WindowGroup("Demo · edge-dmz", id: "demo") {
            DemoProjectWindow()
                .environment(recent)
                .environment(preferences)
                .environment(session)
                .environmentObject(updates)
                .environment(\.language, preferences.language)
                .environment(\.locale, preferences.language.locale)
                .workspaceAppearance(preferences.theme)
        }
        .defaultSize(width: 1100, height: 730)
        Window(preferences.language("Tastaturkürzel", "Keyboard Shortcuts"), id: "shortcuts") {
            ShortcutsWindow()
                .environment(\.language, preferences.language)
                .environment(\.locale, preferences.language.locale)
                .workspaceAppearance(preferences.theme)
        }
        .windowResizability(.contentSize)
        .commandsRemoved()
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        MenuBarExtra(isInserted: menuBarInserted) {
            MenuBarContent(monitor: monitor, router: router)
                .environment(\.language, preferences.language)
                .environment(\.locale, preferences.language.locale)
        } label: {
            MenuBarLabel(monitor: monitor)
                .environment(\.language, preferences.language)
                .environment(\.locale, preferences.language.locale)
        }
        .onChange(of: menuBar, initial: true) { _, shown in
            // The status item reports on the host even without an open window.
            monitor?.background = shown
            guard case .success(let host) = connection else { return }
            host.operations.onFinish = { [preferences, monitor = host.monitor] operations in
                JobNotifier.report(operations, language: preferences.language)
                Task { await monitor.refresh() }
            }
        }
    }
}

@MainActor private struct HostResources {
    let client: SupervisorClient
    let images: ImageResourceModel
    let operations = ProjectOperationStore()
    let monitor: HostMonitor

    init() throws {
        let client = SupervisorClient(endpoint: try SupervisorEndpoint.resolve())
        self.client = client
        monitor = HostMonitor(client: client, operations: operations)
        images = ImageResourceModel(client: client)
    }
}

enum WorkspacePage: Hashable {
    case dashboard, inventory, project(String), projectVMs(String), networks, containers, images, defaultDocker
    case recent, settings, doctor, errors, debug, uplink, topology, sources

    var showsVMs: Bool {
        switch self {
        case .inventory, .projectVMs, .debug, .topology: true
        default: false
        }
    }
}

private struct ProjectWindow: View {
    @Environment(RecentProjects.self) private var recent
    @Environment(\.language) private var l
    @Environment(SessionDiagnostics.self) private var session
    @Environment(\.workspacePalette) private var palette
    @Environment(\.openWindow) private var openWindow
    let host: HostResources
    let router: WorkspaceRouter
    let quitDelegate: TopologyQuitDelegate
    private var client: SupervisorClient { host.client }
    @State private var page: WorkspacePage = .dashboard
    @State private var model: ProjectWindowModel?
    @Environment(\.controlActiveState) private var activation
    @State private var windowID = UUID()
    @State private var editor: TopologyEditorModel?
    @State private var pendingNavigation: Navigation?
    @State private var terminals = TerminalDock()
    @State private var containerTerminal: ContainerTerminalPreference.Selection?
    @State private var setupIssue: DiagnosticIssue?
    @State private var selectingFolder = false
    @State private var creatingProject = false
    @State private var showingStatus = false
    @State private var refreshID = 0
    @State private var power: VMPower
    @State private var section: VMSection = .logs
    @State private var planRequest: PlanRequest?
    @State private var stackRequest: StackRequest?
    @State private var quickOpen = false
    @State private var quickChoice: QuickEntry?
    @State private var backStack: [Destination] = []
    @State private var forwardStack: [Destination] = []

    init(host: HostResources, router: WorkspaceRouter, quitDelegate: TopologyQuitDelegate) {
        self.host = host
        self.router = router
        self.quitDelegate = quitDelegate
        _power = State(initialValue: VMPower(client: host.client))
    }

    var body: some View {
        Group {
            if let model {
                workspace(model)
            } else { ProgressView() }
        }
        .frame(minWidth: 700, minHeight: 450)
        .background { TerminalWindowLifetime(dock: terminals) }
        .background { WindowProbe { router.register(windowID, window: $0) } }
        .task { await host.monitor.watch() }
        .task {
            if model == nil {
                let windowModel = ProjectWindowModel(api: client)
                windowModel.reportFailure = session.record
                model = windowModel
                power.changed = { [monitor = host.monitor] in
                    windowModel.refresh()
                    Task { await monitor.refresh() }
                }
            }
            model?.start(loadVMs: page.showsVMs)
        }
        .windowDismissBehavior(editor?.saving == true ? .disabled : .automatic)
        .dismissalConfirmationDialog(l("Ungespeicherte Änderungen verwerfen?", "Discard unsaved changes?"),
                                     shouldPresent: editor?.hasChanges == true) {
            Button(l("Abbrechen", "Cancel"), role: .cancel) {}
            Button(l("Verwerfen", "Discard"), role: .destructive) {}
        } message: {
            Text(l("Beim Schließen gehen die Topologieänderungen in diesem Fenster verloren.",
                   "Closing this window will discard its topology changes."))
        }
        .onChange(of: activation) { _, state in
            if state == .key { router.activated(windowID) }
        }
        .onDisappear { router.unregister(windowID); editor?.close(); model?.close() }
        .alert(l("Projektordner konnte nicht geöffnet werden", "Could not open project folder"),
               isPresented: Binding(get: { setupIssue != nil }, set: { if !$0 { setupIssue = nil } })) {
            Button("OK") { setupIssue = nil }
        } message: { if let setupIssue { Text(l.message(setupIssue.reason)) } }
    }

    private func workspace(_ model: ProjectWindowModel) -> some View {
        sheets(split(model), model: model)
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
    }

    private func split(_ model: ProjectWindowModel) -> some View {
        NavigationSplitView {
            WorkspaceSidebar(model: model, page: page, saving: editor?.saving == true,
                             monitor: host.monitor, errorCount: session.entries.count,
                             send: { handle($0, model: model) }) { next, project in
                navigate(next, model: model, project: project)
            }
            .navigationSplitViewColumnWidth(min: 185, ideal: 225, max: 300)
        } detail: {
            VStack(spacing: 0) {
                ConnectionBanner(monitor: host.monitor)
                VolumeBanner(monitor: host.monitor)
                powerFailure
                pageContent(model)
                    .onPreferenceChange(ContainerTerminalPreference.self) { containerTerminal = $0 }
                // Outside the page switch. Hiding a tab must preserve its
                // scrollback and existing helper connection.
                WindowTerminals(dock: terminals, selected: visibleTerminal(model))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .alert(l("Ungespeicherte Änderungen verwerfen?", "Discard unsaved changes?"),
               isPresented: Binding(get: { pendingNavigation != nil },
                                    set: { if !$0 { pendingNavigation = nil } }),
               presenting: pendingNavigation) { pending in
            Button(l("Abbrechen", "Cancel"), role: .cancel) {}
            Button(l("Verwerfen", "Discard"), role: .destructive) { perform(pending.destination, model: model, step: pending.step) }
        } message: { _ in
            Text(l("Die Änderungen an der Topologie gehen beim Wechsel verloren.",
                   "Leaving this page will discard your topology changes."))
        }
        .navigationTitle(title(model))
        .navigationSubtitle(subtitle(model))
        .toolbar { toolbar(model) }
        .focusedSceneValue(\.workspaceActions, actions(model))
        .onChange(of: model.projects) { _, projects in
            // Another client removed the open project from the registry.
            guard let open = model.selectedProject, !projects.contains(where: { $0.id == open.id }) else { return }
            navigate(.dashboard, model: model, project: nil)
        }
        .onChange(of: router.request, initial: true) {
            if let intent = router.take(for: windowID) { handle(intent, model: model) }
        }
    }

    private func sheets(_ content: some View, model: ProjectWindowModel) -> some View {
        content
            .onChange(of: model.selectedVMID) { section = .logs }
            .sheet(isPresented: $quickOpen, onDismiss: runQuickChoice) {
                QuickOpenView(entries: quickEntries(model)) { quickChoice = $0 }
            }
            .sheet(item: $stackRequest) { request in stackConfirmation(request, model: model) }
            .sheet(item: $power.pending) { request in
                ConfirmationSheet(id: "vm.confirm", title: request.action.label(l) + "?",
                                  message: l("Die laufenden Dienste von \(request.vm) werden unterbrochen.",
                                             "Running services on \(request.vm) will be interrupted."),
                                  action: request.action.label(l)) { power.perform(request.action, vm: request.vm) }
            }
    }

    private func title(_ model: ProjectWindowModel) -> String {
        switch page {
        case .dashboard: "Dashboard"
        case .recent: l("Zuletzt geöffnet", "Recent projects")
        case .images: "Images"
        case .defaultDocker: "Default-Docker"
        case .containers: l("Container", "Containers")
        case .networks: l("Netze", "Networks")
        case .doctor: "Doctor"
        case .settings: l("Einstellungen", "Settings")
        case .errors: l("Sitzungsfehler", "Session errors")
        case .debug: l("Projekt-Debug", "Project debug")
        case .topology: l("Topologie", "Topology")
        case .uplink: "OIDC"
        case .sources: l("Git-Quellen", "Git sources")
        case .project: l("Betrieb", "Operations")
        default: shownVM(model) ?? (page == .inventory ? l("Alle VMs", "All VMs") : l("Virtuelle Maschinen", "Virtual machines"))
        }
    }

    /// The VM whose detail fills the page, if any.
    private func shownVM(_ model: ProjectWindowModel) -> String? {
        page.showsVMs && page != .debug && page != .topology ? model.selectedVMID : nil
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
                             localOpenedAt: recent.visitDates,
                             send: { handle($0, model: model) },
                             openDemo: { openWindow(id: "demo") })
        case .project:
            if let project = model.selectedProject {
                ProjectOperationsView(model: host.operations.operations(for: project, client: client),
                                      refreshID: refreshID, planRequest: planRequest,
                                      openVM: { navigate(.projectVMs(project.id), model: model, project: project, vm: $0.id) },
                                      navigate: { navigate($0, model: model, project: project) }).id(project)
            }
        case .inventory, .projectVMs:
            WorkspaceDetail(model: model, terminals: terminals, client: client, power: power, section: $section)
        case .networks: NetworkResourcesView(project: model.selectedProject, client: client,
                                              navigate: { navigate($0, model: model, project: model.selectedProject) },
                                              openTopology: { navigate(.topology, model: model, project: $0) }).id(refreshID)
        case .containers: ContainerResourcesView(project: model.selectedProject, client: client, terminals: terminals, refreshID: refreshID,
                                                  navigate: { navigate($0, model: model, project: model.selectedProject) })
        case .images: ImageResourceView(model: host.images)
        case .defaultDocker:
            DefaultDockerPage(client: client, terminals: terminals, refreshID: refreshID,
                              navigate: { navigate($0, model: model, project: model.selectedProject) })
        case .topology:
            if let editor {
                TopologyEditorView(model: editor, states: Dictionary(model.vms.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
                                   openVM: { name in
                                       navigate(.projectVMs(editor.scopeID), model: model, project: editor.project,
                                                vm: (editor.document?.project ?? editor.scopeID) + "/" + name)
                                   },
                                   showPlan: {
                                       navigate(.project(editor.scopeID), model: model, project: editor.project,
                                                plan: PlanRequest(details: false))
                                   })
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("workspace.topology")
                    .id(editor.sessionID)
            }
        case .recent:
            RecentProjectsView { item in open(URL(fileURLWithPath: item.path, isDirectory: true), model: model) }
        case .settings: HostSettingsView(client: client)
        case .errors: ErrorHistoryView()
        case .doctor: DoctorView(client: client, project: model.selectedProject)
        case .debug:
            if let project = model.selectedProject {
                ProjectDebugView(client: client, project: project, vms: model.vms,
                                 inventoryReady: model.inventoryState == .ready).id(project.id)
            }
        case .uplink:
            if let project = model.selectedProject {
                UplinkPage(project: project, client: client).id(project.id)
            }
        case .sources:
            if let project = model.selectedProject {
                SourcesPage(project: project, client: client,
                            openOperations: { navigate(.project(project.id), model: model, project: project) }).id(project.id)
            }
        }
    }

    private func visibleTerminal(_ model: ProjectWindowModel) -> UUID? {
        if page == .inventory || page == model.selectedProject.map({ .projectVMs($0.id) }), let vm = model.selectedVMID {
            return terminals.selected(.vm(vm))
        }
        if page == .containers, let containerTerminal, containerTerminal.projectID == model.selectedProject?.id {
            return containerTerminal.tabID
        }
        if page == .defaultDocker, let containerTerminal, containerTerminal.projectID == DefaultDocker.project {
            return containerTerminal.tabID
        }
        return nil
    }

    private func open(_ folder: URL, model: ProjectWindowModel) {
        model.openProject(folder: folder, loadVMs: false, onOpen: { project in
            navigate(.project(project.id), model: model, project: project)
        }, onError: { setupIssue = DiagnosticIssue($0) })
    }

    private struct Destination: Equatable {
        let page: WorkspacePage
        let project: SupervisorProject?
        var vm: String?
        var plan: PlanRequest?
    }

    private struct StackRequest: Identifiable {
        let id = UUID()
        let action: StackOperation
        let project: SupervisorProject
        let journalID: String?
    }

    private enum Step { case visit, back, forward }

    /// Waits until the user discards the topology draft.
    private struct Navigation {
        let destination: Destination
        let step: Step
    }

    /// Choosing the current page again returns from a VM to its list.
    private func navigate(_ next: WorkspacePage, model: ProjectWindowModel, project: SupervisorProject? = nil,
                          vm: String? = nil, plan: PlanRequest? = nil) {
        go(Destination(page: next, project: project, vm: vm, plan: plan), model: model, step: .visit)
    }

    private func go(_ destination: Destination, model: ProjectWindowModel, step: Step) {
        guard editor?.saving != true else { return }
        if destination.page == page, destination.project == model.selectedProject {
            model.selectVM(destination.vm)
            if let plan = destination.plan { planRequest = plan }
            return
        }
        if editor?.hasChanges == true { pendingNavigation = Navigation(destination: destination, step: step) } else { perform(destination, model: model, step: step) }
    }

    private func perform(_ destination: Destination, model: ProjectWindowModel, step: Step = .visit) {
        remember(Destination(page: page, project: model.selectedProject), step: step)
        editor?.close()
        editor = nil
        model.selectProject(destination.project, loadVMs: destination.page.showsVMs)
        if destination.page == .topology, let project = destination.project {
            let session = TopologyEditorModel(project: project, windowID: windowID, files: ProjectTopologyFiles(client: client, project: project))
            quitDelegate.track(session)
            editor = session
        }
        if case .project = destination.page, let project = destination.project {
            recent.remember(path: project.path, name: project.name)
        }
        page = destination.page
        planRequest = destination.plan
        if let vm = destination.vm { model.selectVM(vm) }
    }

    private func remember(_ place: Destination, step: Step) {
        switch step {
        case .visit:
            backStack = (backStack + [place]).suffix(50)
            forwardStack = []
        case .back:
            _ = backStack.popLast()
            forwardStack.append(place)
        case .forward:
            _ = forwardStack.popLast()
            backStack.append(place)
        }
    }

    private func goBack(_ model: ProjectWindowModel) {
        if model.selectedVMID != nil { model.selectVM(nil); return }
        if let place = backStack.last { go(place, model: model, step: .back) }
    }

    private func goForward(_ model: ProjectWindowModel) {
        if let place = forwardStack.last { go(place, model: model, step: .forward) }
    }

    // MARK: Commands

    private var asking: Bool {
        creatingProject || selectingFolder || quickOpen || stackRequest != nil || power.pending != nil || pendingNavigation != nil
    }

    private func handle(_ intent: WorkspaceIntent, model: ProjectWindowModel) {
        // One question at a time. The open sheet is already in front of the user.
        guard !asking else { NSSound.beep(); return }
        switch intent {
        case .show(let page, let project): navigate(page, model: model, project: project)
        case .showVM(let vm, let project):
            navigate(project.map { .projectVMs($0.id) } ?? .inventory, model: model, project: project, vm: vm)
        case .stack(let action, let project):
            let operations = host.operations.operations(for: project, client: client)
            stackRequest = StackRequest(action: action, project: project, journalID: operations.status?.recovery?.journal?.id)
        case .vm(let action, let vm, _): power.request(action, vm: vm)
        case .createProject: creatingProject = true
        case .openFolder: selectingFolder = true
        case .quickOpen: quickOpen = true
        case .open(let item): open(URL(fileURLWithPath: item.path, isDirectory: true), model: model)
        }
    }

    private func stackConfirmation(_ request: StackRequest, model: ProjectWindowModel) -> some View {
        let operations = host.operations.operations(for: request.project, client: client)
        return ConfirmStackOperation(action: request.action, project: request.project.name, journalID: request.journalID,
                                     allowed: operations.allows(request.action)
                                        && operations.status?.recovery?.journal?.id == request.journalID) { force in
            operations.submit(request.action, journalID: request.journalID, force: force)
            stackRequest = nil
            // The job's progress belongs in front of whoever started it.
            navigate(.project(request.project.id), model: model, project: request.project)
        }
    }

    private func refresh(_ model: ProjectWindowModel) {
        model.refresh()
        refreshID += 1
        if page == .images { Task { await host.images.reload() } }
        Task { await host.monitor.refresh() }
    }

    private func actions(_ model: ProjectWindowModel) -> WorkspaceActions {
        let project = model.selectedProject
        let vm = model.selectedVMID.flatMap { id in
            model.inspection.flatMap { $0.vm.id == id ? $0.vm : nil } ?? model.vms.first { $0.id == id }
        }
        let scope = vm.map { TerminalDock.Scope.vm($0.id) }
        let tabs = scope.map { scope in terminals.tabs.filter { $0.scope == scope } } ?? []
        var actions = WorkspaceActions(send: { handle($0, model: model) })
        actions.page = page
        actions.project = project
        actions.operations = project.map { host.operations.operations(for: $0, client: client) }
        actions.projects = model.projects
        actions.vm = vm
        actions.vmAddresses = vm == nil ? [] : model.inspection?.ips ?? []
        actions.power = power
        actions.canOpenShell = vm.map { $0.isRunning && terminals.canOpenShell(on: $0.id) } ?? false
        actions.canGoBack = model.selectedVMID != nil || !backStack.isEmpty
        actions.canGoForward = !forwardStack.isEmpty
        actions.hasTerminal = !tabs.isEmpty
        actions.readPlan = { details in
            if let project {
                navigate(.project(project.id), model: model, project: project, plan: PlanRequest(details: details))
            }
        }
        actions.back = { goBack(model) }
        actions.forward = { goForward(model) }
        actions.refresh = { refresh(model) }
        guard let vm, let scope else { return actions }
        actions.openShell = { terminals.openShell(on: vm.id) }
        actions.openConsole = { terminals.openConsole(on: vm.id) }
        actions.showLogs = { section = .logs; terminals.hideTerminal(on: vm.id) }
        actions.closeTerminal = {
            if let tab = tabs.first(where: { $0.id == terminals.selected(scope) }) { terminals.remove(tab) }
        }
        actions.cycleTerminal = { step in
            guard !tabs.isEmpty else { return }
            let index = tabs.firstIndex { $0.id == terminals.selected(scope) } ?? (step > 0 ? -1 : 0)
            terminals.select(tabs[(index + step + tabs.count) % tabs.count])
        }
        return actions
    }

    private func quickEntries(_ model: ProjectWindowModel) -> [QuickEntry] {
        QuickEntries.build(l, projects: model.projects, project: model.selectedProject, vms: model.vms, monitor: host.monitor,
                           readPlan: actions(model).readPlan) { handle($0, model: model) }
    }

    private func runQuickChoice() {
        guard let choice = quickChoice else { return }
        quickChoice = nil
        choice.run()
    }

    @ToolbarContentBuilder private func toolbar(_ model: ProjectWindowModel) -> some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button(l("Zurück", "Back"), systemImage: "chevron.backward") { goBack(model) }
                .disabled(model.selectedVMID == nil && backStack.isEmpty)
                .help(l("Zurück (⌘[)", "Back (⌘[)"))
                .accessibilityIdentifier("workspace.back")
            Button(l("Vorwärts", "Forward"), systemImage: "chevron.forward") { goForward(model) }
                .disabled(forwardStack.isEmpty)
                .help(l("Vorwärts (⌘])", "Forward (⌘])"))
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button(l("Schnellzugriff", "Quick open"), systemImage: "magnifyingglass") { quickOpen = true }
                .help(l("Projekt, VM, Seite oder Aktion suchen (⌘K)", "Find a project, VM, page or action (⌘K)"))
                .accessibilityIdentifier("toolbar.quick-open")
            Menu(l("Hinzufügen", "Add"), systemImage: "plus") {
                Button(l("Projekt anlegen …", "Create Project…"), systemImage: "plus.square") { creatingProject = true }
                Button(l("Projektordner öffnen …", "Open Project Folder…"), systemImage: "folder") { selectingFolder = true }
                Button(l("Beispielprojekt öffnen", "Open example project"), systemImage: "shippingbox") { openWindow(id: "demo") }
            }
            .help(l("Projekt anlegen oder öffnen", "Create or open a project"))
            Button(l("Aktualisieren", "Refresh"), systemImage: "arrow.clockwise") { refresh(model) }
                .help(l("Aktualisieren (⌘R)", "Refresh (⌘R)"))
            Button(l("Supervisor-Verbindung", "Supervisor connection"),
                   systemImage: host.monitor.state == .ready ? "bolt.horizontal.circle" : "bolt.horizontal.circle.fill") { showingStatus.toggle() }
                .help(MenuBarContent.summary(host.monitor, l))
                .popover(isPresented: $showingStatus) { SupervisorStatusView(client: client) }
        }
    }

    /// Context of the title: the project, or the VM list a VM detail belongs to.
    private func subtitle(_ model: ProjectWindowModel) -> String {
        if page == .inventory { return shownVM(model) == nil ? "" : l("Alle VMs", "All VMs") }
        guard let project = model.selectedProject else { return "" }
        switch page {
        case .dashboard, .recent, .settings, .images, .defaultDocker, .errors: return ""
        default: return project.name
        }
    }

    @ViewBuilder private var powerFailure: some View {
        if let failure = power.failure {
            HStack {
                Label(failure.vm + ": " + failure.message.text(l), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.danger).textSelection(.enabled)
                Spacer()
                Button(l("Schließen", "Close"), systemImage: "xmark") { power.dismissFailure() }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(palette.danger.opacity(0.10))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("vm.power-failure")
        }
    }
}

private struct OfflineWorkspace: View {
    let issue: DiagnosticIssue
    @Environment(\.language) private var l
    @Environment(SessionDiagnostics.self) private var session
    @State private var page: WorkspacePage = .doctor

    var body: some View {
        NavigationSplitView {
            List {
                Button("Doctor") { page = .doctor }.accessibilityIdentifier("nav.doctor")
                Button(l("Sitzungsfehler", "Session errors")) { page = .errors }.accessibilityIdentifier("nav.errors")
                Button(l("Einstellungen", "Settings")) { page = .settings }.accessibilityIdentifier("nav.settings")
            }
        } detail: {
            switch page {
            case .settings: HostSettingsView()
            case .errors: ErrorHistoryView()
            default: IssueNotice(issue: issue)
            }
        }
        .focusedSceneValue(\.workspaceActions, WorkspaceActions(send: {
            if case .show(let next, _) = $0 { page = next }
        }))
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
