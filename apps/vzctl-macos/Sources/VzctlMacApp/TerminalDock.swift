import SupervisorKit
import NativeToolsKit
import SwiftUI

struct ContainerTerminalTarget: Hashable {
    let projectID: String
    let vmID: String
    let id: DockerContainerID
}

// Only the currently rendered container detail can present its session.
struct ContainerTerminalPreference: PreferenceKey {
    struct Selection: Equatable { let projectID: String; let tabID: UUID }
    static let defaultValue: Selection? = nil
    static func reduce(value: inout Selection?, nextValue: () -> Selection?) {
        if let next = nextValue() { value = next }
    }
}

@MainActor @Observable
final class TerminalDock {
    enum Scope: Hashable {
        case vm(String)
        case container(ContainerTerminalTarget)

        var vmID: String {
            switch self {
            case .vm(let id): id
            case .container(let target): target.vmID
            }
        }
    }

    struct Tab: Identifiable {
        let session: TerminalSession
        let scope: Scope
        let mode: TerminalMode
        let title: String
        var id: UUID { session.sessionID }
    }

    private let windowID = UUID()
    private(set) var tabs: [Tab] = []
    private var selection: [Scope: UUID] = [:]
    private var shellNumber = 0

    func selected(_ scope: Scope) -> UUID? { selection[scope] }
    func select(_ tab: Tab) { selection[tab.scope] = tab.id }
    /// Shows the VM's fixed sections again; sessions keep running.
    func hideTerminal(on vm: String) { selection.removeValue(forKey: .vm(vm)) }

    func openConsole(on vm: String) { open(.console, scope: .vm(vm), title: "Konsole") }
    func canOpenShell(on vm: String) -> Bool {
        tabs.count { $0.scope == .vm(vm) && $0.mode == .shell } < 8
    }

    func openShell(on vm: String) {
        guard canOpenShell(on: vm) else { return }
        shellNumber += 1
        open(.shell, scope: .vm(vm), title: "Shell \(shellNumber)")
    }
    func openContainer(_ target: ContainerTerminalTarget) {
        open(.container(target.id), scope: .container(target), title: "Container \(target.id.value)")
    }

    private func open(_ mode: TerminalMode, scope: Scope, title: String) {
        if mode != .shell, let previous = tabs.first(where: { $0.mode == mode && $0.scope == scope }) {
            if !previous.session.closed { select(previous); return }
            remove(previous)
        }
        let session = TerminalSession(terminal: mode, windowID: windowID, vmID: scope.vmID)
        let tab = Tab(session: session, scope: scope, mode: mode, title: title)
        tabs.append(tab)
        select(tab)
    }

    func remove(_ tab: Tab) {
        tab.session.close()
        tabs.removeAll { $0.id == tab.id }
        if selected(tab.scope) == tab.id { selection[tab.scope] = tabs.last { $0.scope == tab.scope }?.id }
    }

    func close() {
        for tab in tabs { tab.session.close() }
        tabs.removeAll()
        selection.removeAll()
    }
}

struct WindowTerminals: View {
    @Environment(\.language) private var l
    let dock: TerminalDock
    let selected: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let tab = dock.tabs.first(where: { $0.id == selected }) {
                Text(status(tab.session)).textSelection(.enabled)
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal).padding(.top, 6)
                    .accessibilityIdentifier("terminal.status")
                    .toolbar { sessionActions(tab) }
            }
            // Each session owns its screen. Hidden tabs stay mounted and keep
            // receiving output through VM, log and tab changes.
            ZStack {
                ForEach(dock.tabs) { tab in
                    TerminalSessionView(session: tab.session, active: selected == tab.id)
                        .accessibilityHidden(selected != tab.id)
                        .allowsHitTesting(selected == tab.id)
                }
            }
        }
        .frame(height: selected == nil ? 0 : nil)
        .clipped()
        .accessibilityHidden(selected == nil)
    }

    @ToolbarContentBuilder private func sessionActions(_ tab: TerminalDock.Tab) -> some ToolbarContent {
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            Button(l("Trennen", "Detach"), systemImage: "eject") { tab.session.close() }
                .help(l("Sitzung trennen (Ctrl-P Ctrl-Q)", "Detach session (Ctrl-P Ctrl-Q)"))
                .disabled(tab.session.closed)
                .accessibilityIdentifier("terminal.detach")
            Button(l("Tab schließen", "Close tab"), systemImage: "xmark") { dock.remove(tab) }
                .help(l("Tab schließen (⌥⌘W)", "Close tab (⌥⌘W)"))
                .accessibilityIdentifier("terminal.remove")
        }
    }

    private func status(_ session: TerminalSession) -> String {
        if let error = session.error { return error.text(l) }
        if let code = session.exitStatus { return l("Beendet (\(code))", "Exited (\(code))") }
        if session.closed { return l("Getrennt", "Disconnected") }
        return session.connected ? l("Verbunden", "Connected") : l("Verbindung wird geöffnet …", "Connecting…")
    }
}

/// Bind teardown to this NSWindow, including when a different window is closing.
struct TerminalWindowLifetime: NSViewRepresentable {
    let dock: TerminalDock
    func makeNSView(context: Context) -> NSView { WindowProbe(dock: dock) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class WindowProbe: NSView {
        weak var dock: TerminalDock?
        init(dock: TerminalDock) { self.dock = dock; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window { NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window) }
            if let newWindow {
                NotificationCenter.default.addObserver(self, selector: #selector(windowClosing(_:)),
                                                       name: NSWindow.willCloseNotification, object: newWindow)
            }
            super.viewWillMove(toWindow: newWindow)
        }
        @objc private func windowClosing(_ notification: Notification) { dock?.close() }
    }
}
