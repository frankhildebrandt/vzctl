import AppKit
import SupervisorKit
import SwiftUI

/// The state of the key workspace window, as its menu commands need it.
struct WorkspaceActions {
    var page: WorkspacePage = .dashboard
    var project: SupervisorProject?
    var operations: ProjectOperations?
    var projects: [SupervisorProject] = []
    var vm: ProjectVM?
    var vmAddresses: [String] = []
    var power: VMPower?
    var canOpenShell = false
    var canGoBack = false
    var canGoForward = false
    var hasTerminal = false
    let send: (WorkspaceIntent) -> Void
    var readPlan: (_ details: Bool) -> Void = { _ in }
    var back: () -> Void = {}
    var forward: () -> Void = {}
    var refresh: () -> Void = {}
    var openShell: () -> Void = {}
    var openConsole: () -> Void = {}
    var showLogs: () -> Void = {}
    var closeTerminal: () -> Void = {}
    var cycleTerminal: (_ step: Int) -> Void = { _ in }

    func navigate(_ page: WorkspacePage) { send(.show(page, project)) }
}

extension FocusedValues {
    @Entry var workspaceActions: WorkspaceActions?
}

/// Pages of a project in their sidebar order. ⌘1–⌘8 follow it.
struct ProjectDestination: Identifiable {
    let page: WorkspacePage
    let id: String
    let german, english, symbol: String

    static func all(_ project: SupervisorProject) -> [ProjectDestination] {
        [.init(page: .project(project.id), id: "workspace.project." + project.id,
               german: "Betrieb", english: "Operations", symbol: "play.square"),
         .init(page: .projectVMs(project.id), id: "workspace.project-vms",
               german: "Virtuelle Maschinen", english: "Virtual machines", symbol: "desktopcomputer"),
         .init(page: .containers, id: "workspace.containers", german: "Container", english: "Containers", symbol: "shippingbox"),
         .init(page: .networks, id: "workspace.networks", german: "Netze", english: "Networks", symbol: "network"),
         .init(page: .topology, id: "workspace.topology-nav", german: "Topologie", english: "Topology",
               symbol: "point.3.connected.trianglepath.dotted"),
         .init(page: .sources, id: "nav.sources", german: "Git-Quellen", english: "Git sources",
               symbol: WorkspaceSymbol.sources),
         .init(page: .uplink, id: "nav.uplink", german: "OIDC", english: "OIDC", symbol: "key"),
         .init(page: .debug, id: "nav.debug", german: "Projekt-Debug", english: "Project debug", symbol: "ladybug")]
    }
}

struct WorkspaceCommands: Commands {
    let l: NativeLanguage
    let recent: RecentProjects
    let router: WorkspaceRouter
    @FocusedValue(\.workspaceActions) private var actions
    @Environment(\.openWindow) private var openWindow

    private static let docs = URL(string: "https://frankhildebrandt.github.io/vzctl/")!

    var body: some Commands {
        fileMenu
        CommandGroup(replacing: .appSettings) {
            Button(l("Einstellungen …", "Settings…")) { actions?.navigate(.settings) }
                .keyboardShortcut(",").disabled(actions == nil)
        }
        SidebarCommands()
        CommandGroup(after: .sidebar) {
            Button(l("Aktualisieren", "Refresh")) { actions?.refresh() }.keyboardShortcut("r").disabled(actions == nil)
            Divider()
        }
        goMenu
        projectMenu
        vmMenu
        CommandMenu(l("Diagnose", "Diagnostics")) {
            Button("Doctor") { actions?.navigate(.doctor) }
                .keyboardShortcut("4", modifiers: [.command, .option]).disabled(actions == nil)
            Button(l("Fehler dieser Sitzung", "Session errors")) { actions?.navigate(.errors) }
                .keyboardShortcut("5", modifiers: [.command, .option]).disabled(actions == nil)
        }
        CommandGroup(replacing: .help) {
            Button(l("vzctl-Dokumentation", "vzctl Documentation")) { NSWorkspace.shared.open(Self.docs) }
                .keyboardShortcut("?", modifiers: .command)
            Button(l("Tastaturkürzel", "Keyboard Shortcuts")) { openWindow(id: "shortcuts") }
                .keyboardShortcut("/", modifiers: .command)
        }
    }

    private var fileMenu: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(l("Neues Fenster", "New Window")) { openWindow(id: "workspace") }.keyboardShortcut("n")
            Divider()
            Button(l("Projekt anlegen …", "Create Project…")) { send(.createProject) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button(l("Projektordner öffnen …", "Open Project Folder…")) { send(.openFolder) }
                .keyboardShortcut("o")
            Menu(l("Zuletzt geöffnet", "Open Recent")) {
                ForEach(recent.projects.prefix(10)) { item in
                    Button(item.name) { send(.open(item)) }
                }
                if recent.projects.isEmpty { Text(l("Keine Projekte", "No projects")) }
                Divider()
                Button(l("Alle anzeigen", "Show All")) { send(.show(.recent, nil)) }
            }
            Button(l("Beispielprojekt öffnen", "Open example project")) { openWindow(id: "demo") }
        }
    }

    private var goMenu: some Commands {
        CommandMenu(l("Gehe zu", "Go")) {
            Button(l("Schnellzugriff …", "Quick Open…")) { send(.quickOpen) }.keyboardShortcut("k")
            Divider()
            Button(l("Zurück", "Back")) { actions?.back() }.keyboardShortcut("[").disabled(actions?.canGoBack != true)
            Button(l("Vorwärts", "Forward")) { actions?.forward() }.keyboardShortcut("]").disabled(actions?.canGoForward != true)
            Divider()
            Button("Dashboard") { send(.show(.dashboard, nil)) }.keyboardShortcut("0", modifiers: [.command])
            if let project = actions?.project {
                ForEach(Array(ProjectDestination.all(project).enumerated()), id: \.element.id) { index, item in
                    Button(l(item.german, item.english)) { actions?.send(.show(item.page, project)) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                }
            }
            Divider()
            Button(l("Alle VMs", "All VMs")) { send(.show(.inventory, nil)) }
                .keyboardShortcut("1", modifiers: [.command, .option])
            Button(l("Alle Netze", "All Networks")) { send(.show(.networks, nil)) }
                .keyboardShortcut("2", modifiers: [.command, .option])
            Button("Images") { actions?.navigate(.images) }
                .keyboardShortcut("3", modifiers: [.command, .option]).disabled(actions == nil)
            Divider()
            Menu(l("Projekt wechseln", "Switch Project")) {
                ForEach(Array((actions?.projects ?? []).prefix(9).enumerated()), id: \.element.id) { index, project in
                    Button(project.name) { actions?.send(.show(.project(project.id), project)) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .control)
                }
            }.disabled(actions?.projects.isEmpty != false)
        }
    }

    private var projectMenu: some Commands {
        CommandMenu(l("Projekt", "Project")) {
            Button("Plan") { actions?.readPlan(false) }
                .keyboardShortcut("p", modifiers: [.command, .shift]).disabled(actions?.project == nil)
            Button("Diff") { actions?.readPlan(true) }
                .keyboardShortcut("d", modifiers: [.command, .shift]).disabled(actions?.project == nil)
            Divider()
            stack(.up, key: .upArrow)
            stack(.apply, key: .return)
            stack(.down, key: .downArrow)
            Divider()
            stack(.resume)
            stack(.abort)
            Divider()
            Button(l("Konfiguration bearbeiten", "Edit Configuration")) { actions?.project.map(ProjectFolder.edit) }
                .keyboardShortcut("e", modifiers: [.command, .shift]).disabled(actions?.project == nil)
            Button(l("Im Finder zeigen", "Show in Finder")) { actions?.project.map(ProjectFolder.reveal) }
                .disabled(actions?.project == nil)
            Button(l("Im Terminal öffnen", "Open in Terminal")) { actions?.project.map(ProjectFolder.terminal) }
                .disabled(actions?.project == nil)
            Divider()
            stack(.purge)
        }
    }

    @ViewBuilder private func stack(_ action: StackOperation, key: KeyEquivalent? = nil) -> some View {
        let button = Button(action.menuLabel(l)) {
            if let project = actions?.project { actions?.send(.stack(action, project)) }
        }.disabled(actions?.operations?.allows(action) != true)
        if let key { button.keyboardShortcut(key, modifiers: [.command, .option]) } else { button }
    }

    private var vmMenu: some Commands {
        CommandMenu("VM") {
            power(.start, "u")
            power(.stop, "x")
            power(.restart, "r")
            Divider()
            if let vm = actions?.vm, let power = actions?.power {
                VMDisplayButton(vm: vm, power: power)
            }
            Button(l("Neue Shell", "New Shell")) { actions?.openShell() }
                .keyboardShortcut("t").disabled(actions?.canOpenShell != true)
            Button(l("Konsole", "Console")) { actions?.openConsole() }
                .keyboardShortcut("t", modifiers: [.command, .shift]).disabled(actions?.vm?.isRunning != true)
            Button(l("Live-Logs", "Live Logs")) { actions?.showLogs() }
                .keyboardShortcut("l").disabled(actions?.vm == nil)
            Divider()
            Button(l("Nächstes Terminal", "Next Terminal")) { actions?.cycleTerminal(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift]).disabled(actions?.hasTerminal != true)
            Button(l("Vorheriges Terminal", "Previous Terminal")) { actions?.cycleTerminal(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift]).disabled(actions?.hasTerminal != true)
            Button(l("Terminal schließen", "Close Terminal")) { actions?.closeTerminal() }
                .keyboardShortcut("w", modifiers: [.command, .option]).disabled(actions?.hasTerminal != true)
            Divider()
            Button(l("IP-Adresse kopieren", "Copy IP Address")) {
                if let address = actions?.vmAddresses.first { ProjectFolder.copy(address) }
            }
            .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(actions?.vmAddresses.isEmpty != false)
        }
    }

    private func power(_ action: VMAction, _ key: KeyEquivalent) -> some View {
        Button(action.menuLabel(l)) {
            if let vm = actions?.vm { actions?.power?.request(action, vm: vm.id) }
        }
        .keyboardShortcut(key, modifiers: [.command, .control])
        .disabled(actions?.vm.map { $0.powerActions.contains(action) && actions?.power?.busy.contains($0.id) != true } != true)
    }

    private func send(_ intent: WorkspaceIntent) {
        if let actions { actions.send(intent) } else { router.send(intent) { openWindow(id: "workspace") } }
    }
}

/// Keeps the shortcuts discoverable in one place. The menus remain the source of truth.
struct ShortcutsWindow: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette

    private var groups: [(String, [(String, String)])] {
        [(l("Navigation", "Navigation"), [
            ("⌘K", l("Schnellzugriff", "Quick open")), ("⌘0", "Dashboard"),
            ("⌘1 – ⌘8", l("Seiten des Projekts", "Project pages")), ("⌃1 – ⌃9", l("Projekt wechseln", "Switch project")),
            ("⌥⌘1 – ⌥⌘5", l("VMs, Netze, Images, Doctor, Fehler", "VMs, networks, images, Doctor, errors")),
            ("⌘[   ⌘]", l("Zurück, vorwärts", "Back, forward")), ("⌃⌘S", l("Seitenleiste", "Sidebar")),
            ("⌘R", l("Aktualisieren", "Refresh"))]),
         (l("Projekt", "Project"), [
            ("⇧⌘P   ⇧⌘D", "Plan, Diff"), ("⌥⌘↑", "Up"), ("⌥⌘↩", "Apply"), ("⌥⌘↓", "Down"),
            ("⇧⌘E", l("Konfiguration bearbeiten", "Edit configuration")),
            ("⇧⌘N   ⌘O", l("Projekt anlegen, öffnen", "Create, open project"))]),
         (l("Virtuelle Maschine", "Virtual machine"), [
            ("⌃⌘U   ⌃⌘X   ⌃⌘R", l("Starten, stoppen, neu starten", "Start, stop, restart")),
            ("⌘T   ⇧⌘T", l("Neue Shell, Konsole", "New shell, console")), ("⌘L", l("Live-Logs", "Live logs")),
            ("⇧⌘[   ⇧⌘]", l("Terminal wechseln", "Switch terminal")), ("⌥⌘W", l("Terminal schließen", "Close terminal")),
            ("⇧⌘C", l("IP-Adresse kopieren", "Copy IP address"))]),
         (l("Topologie", "Topology"), [
            ("⌘S", l("Änderungen prüfen und speichern", "Review and save changes")),
            ("⌘Z   ⇧⌘Z", l("Widerrufen, wiederholen", "Undo, redo")),
            ("↩", l("Name bearbeiten", "Edit name")), ("⌫", l("Auswahl löschen", "Delete selection")),
            ("← ↑ → ↓", l("Auswahl wechseln", "Change selection"))])]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(groups, id: \.0) { title, rows in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(title).font(.headline).foregroundStyle(palette.accent).accessibilityAddTraits(.isHeader)
                        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 5) {
                            ForEach(rows, id: \.0) { keys, meaning in
                                GridRow {
                                    Text(keys).font(.body.monospaced()).frame(width: 150, alignment: .leading)
                                    Text(meaning).foregroundStyle(palette.muted)
                                }
                            }
                        }
                    }
                }
            }
            .padding(22).frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(palette.ink)
        .background(palette.canvas)
        .frame(width: 440, height: 700)
        .navigationTitle(l("Tastaturkürzel", "Keyboard Shortcuts"))
    }
}
