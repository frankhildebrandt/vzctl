import AppKit
import ServiceManagement
import SupervisorKit
import SwiftUI
import UserNotifications

enum ShellPreference {
    static let menuBar = "vzctl.ui.menuBar.v1"
    static let notifications = "vzctl.ui.notifications.v1"
}

/// The status item stays useful without any open window.
struct MenuBarLabel: View {
    let monitor: HostMonitor?
    @Environment(\.language) private var l

    var body: some View {
        Image(systemName: symbol)
            .accessibilityLabel("vzctl")
            .help(MenuBarContent.summary(monitor, l))
    }

    private var tones: [ProjectTone] {
        guard let monitor else { return [] }
        return monitor.projects.map { monitor.operations(for: $0).tone }
    }

    private var symbol: String {
        guard let monitor, monitor.state == .ready else { return "square.3.layers.3d.slash" }
        if tones.contains(.attention) { return "exclamationmark.triangle" }
        if tones.contains(.working) { return "square.3.layers.3d.middle.filled" }
        return tones.contains(.running) || tones.contains(.partial) ? "square.3.layers.3d.top.filled" : "square.3.layers.3d"
    }
}

struct MenuBarContent: View {
    let monitor: HostMonitor?
    let router: WorkspaceRouter
    @Environment(\.language) private var l
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(Self.summary(monitor, l))
        if let monitor {
            switch monitor.state {
            case .offline, .failed:
                Button(l("Startbefehl kopieren", "Copy start command")) { ProjectFolder.copy(ConnectionBanner.startCommand) }
                Button(l("Erneut verbinden", "Reconnect")) { Task { await monitor.refresh() } }
            default: EmptyView()
            }
            Divider()
            let stopped = monitor.projects.filter { monitor.operations(for: $0).tone == .stopped }
            let collapse = monitor.projects.count > 8 && stopped.count > 1
            ForEach(collapse ? monitor.projects.filter { !stopped.contains($0) } : monitor.projects) { project in
                projectMenu(project, operations: monitor.operations(for: project))
            }
            if collapse {
                Menu(l("Gestoppt (\(stopped.count))", "Stopped (\(stopped.count))")) {
                    ForEach(stopped) { projectMenu($0, operations: monitor.operations(for: $0)) }
                }
            }
        }
        Divider()
        Button(l("vzctl öffnen", "Open vzctl")) { router.showWorkspace { openWindow(id: "workspace") } }
        Button(l("Schnellzugriff …", "Quick Open…")) { send(.quickOpen) }
        Button(l("Projekt anlegen …", "Create Project…")) { send(.createProject) }
        Button(l("Projektordner öffnen …", "Open Project Folder…")) { send(.openFolder) }
        Divider()
        Button("Doctor") { send(.show(.doctor, nil)) }
        Button(l("Einstellungen …", "Settings…")) { send(.show(.settings, nil)) }
        Divider()
        Button(l("vzctl beenden", "Quit vzctl")) { NSApplication.shared.terminate(nil) }
    }

    static func summary(_ monitor: HostMonitor?, _ l: NativeLanguage) -> String {
        guard let monitor else { return l("Supervisor nicht verfügbar", "Supervisor unavailable") }
        switch monitor.state {
        case .offline, .failed: return l("Supervisor nicht erreichbar", "Supervisor unreachable")
        case .idle, .loading: return l("Verbindung wird geprüft …", "Checking connection…")
        case .ready: break
        }
        guard !monitor.projects.isEmpty else { return l("Keine Projekte", "No projects") }
        let active = monitor.projects.count { [.running, .partial, .attention, .working].contains(monitor.operations(for: $0).tone) }
        return l("\(active) von \(monitor.projects.count) Projekten aktiv", "\(active) of \(monitor.projects.count) projects active")
    }

    private func projectMenu(_ project: SupervisorProject, operations: ProjectOperations) -> some View {
        Menu {
            Text(state(operations))
            Divider()
            ProjectMenuItems(project: project, operations: operations, send: send)
            if let vms = operations.status?.runtimeVMs, !vms.isEmpty {
                Divider()
                Menu(l("Virtuelle Maschinen (\(vms.count))", "Virtual machines (\(vms.count))")) {
                    ForEach(vms) { vm in
                        Menu {
                            Button(l("Öffnen", "Open")) { send(.showVM(vm.id, project)) }
                            ForEach(vm.powerActions, id: \.self) { action in
                                Button(action.menuLabel(l)) { send(.vm(action, vm.id, project)) }
                            }
                        } label: { Label(vm.name + " – " + vm.stateLabel(l), systemImage: vm.stateSymbol()) }
                    }
                }
            }
            if let routes = operations.status?.ingress.flatMap({ $0.enabled ? $0.routes : nil }), !routes.isEmpty {
                Menu(l("Im Browser öffnen", "Open in browser")) {
                    ForEach(routes) { route in
                        Button(route.endpoint.host) {
                            if let url = try? route.endpoint.webURL() { NSWorkspace.shared.open(url) }
                        }
                    }
                }
            }
        } label: { Label(project.name, systemImage: operations.tone.symbol) }
    }

    private func state(_ operations: ProjectOperations) -> String {
        if operations.busy, let operation = operations.operation {
            return operation.label(l) + (operations.job?.progress.map { " · \($0.percent) %" } ?? " …")
        }
        guard let status = operations.status else { return operations.tone.label(l) }
        let total = status.inventory?.items.count ?? 0
        return status.phaseLabel(l) + (total > 0 ? " · \(status.runningVMCount)/\(total) VMs" : "")
    }

    private func send(_ intent: WorkspaceIntent) { router.send(intent) { openWindow(id: "workspace") } }
}

/// Offline is the one state in which nothing else on screen can help.
struct ConnectionBanner: View {
    static let startCommand = "vzctl services start"
    let monitor: HostMonitor
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        if let reason {
            HStack(spacing: 10) {
                Image(systemName: "bolt.horizontal.circle.fill").foregroundStyle(palette.warning)
                VStack(alignment: .leading, spacing: 1) {
                    Text(l.message(reason)).fontWeight(.medium)
                    Text(l("Dienste im Terminal starten: ", "Start the services in Terminal: ") + Self.startCommand)
                        .font(.caption).foregroundStyle(palette.muted).textSelection(.enabled)
                }
                Spacer(minLength: 8)
                Button(l("Befehl kopieren", "Copy command")) { ProjectFolder.copy(Self.startCommand) }
                Button(l("Erneut verbinden", "Reconnect")) { Task { await monitor.refresh() } }
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(palette.warning.opacity(0.13))
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("workspace.connection")
        }
    }

    private var reason: String? {
        switch monitor.state {
        case .offline(let reason), .failed(let reason): reason
        default: nil
        }
    }
}

/// Opt-in. A finished job is only worth a notification while the app is in the background.
@MainActor enum JobNotifier {
    static func request() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true
    }

    static func report(_ operations: ProjectOperations, language l: NativeLanguage) {
        guard UserDefaults.standard.bool(forKey: ShellPreference.notifications), !NSApplication.shared.isActive,
              let operation = operations.operation, let status = operations.job?.status,
              status == .succeeded || status == .failed else { return }
        let content = UNMutableNotificationContent()
        content.title = operations.project.name
        content.body = status == .succeeded
            ? l("\(operation.label(l)) abgeschlossen", "\(operation.label(l)) completed")
            : l("\(operation.label(l)) fehlgeschlagen", "\(operation.label(l)) failed")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: operations.jobID ?? UUID().uuidString,
                                                                     content: content, trigger: nil))
    }
}

struct ShellSettings: View {
    @AppStorage(ShellPreference.menuBar) private var menuBar = true
    @AppStorage(ShellPreference.notifications) private var notifications = false
    @Environment(\.language) private var l
    @State private var loginItem = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    @State private var denied = false

    var body: some View {
        Section(l("Bedienung", "Behavior")) {
            Toggle(l("In der Menüleiste anzeigen", "Show in menu bar"), isOn: $menuBar)
                .accessibilityIdentifier("settings.menu-bar")
            Toggle(isOn: Binding(get: { notifications }, set: { setNotifications($0) })) {
                Text(l("Über abgeschlossene Aufträge benachrichtigen", "Notify when jobs finish"))
                Text(denied ? l("In den Systemeinstellungen unter Mitteilungen erlauben.", "Allow notifications in System Settings.")
                            : l("Nur, wenn vzctl im Hintergrund ist.", "Only while vzctl is in the background."))
            }
            .accessibilityIdentifier("settings.notifications")
            Toggle(l("Beim Anmelden öffnen", "Open at login"), isOn: Binding(get: { loginItem }, set: { setLoginItem($0) }))
                .accessibilityIdentifier("settings.login-item")
            if let loginError {
                Label(loginError, systemImage: "exclamationmark.triangle").textSelection(.enabled)
            }
        }
    }

    private func setNotifications(_ enabled: Bool) {
        guard enabled else { notifications = false; return }
        Task {
            let allowed = await JobNotifier.request()
            notifications = allowed
            denied = !allowed
        }
    }

    private func setLoginItem(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch { loginError = error.localizedDescription }
        loginItem = SMAppService.mainApp.status == .enabled
    }
}
