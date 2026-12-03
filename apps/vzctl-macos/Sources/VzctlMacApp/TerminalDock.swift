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
        let session: NativeToolSession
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
    func showLogs(_ vm: String) { selection.removeValue(forKey: .vm(vm)) }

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
        let session = NativeToolSession(terminal: mode, windowID: windowID, vmID: scope.vmID)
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

struct TerminalActions: View {
    @Environment(\.language) private var l
    let dock: TerminalDock
    let vm: String
    let running: Bool

    var body: some View {
        HStack {
            Button(l("Live-Logs", "Live logs")) { dock.showLogs(vm) }
                .accessibilityIdentifier("terminal.logs")
            Button(l("Konsole öffnen", "Open console")) { dock.openConsole(on: vm) }
                .accessibilityIdentifier("terminal.console")
                .disabled(!running)
            Button(l("Shell öffnen", "Open shell")) { dock.openShell(on: vm) }
                .accessibilityIdentifier("terminal.shell")
                .disabled(!running || !dock.canOpenShell(on: vm))
        }
        .buttonStyle(.bordered)

        let tabs = dock.tabs.filter { $0.scope == .vm(vm) }
        if !tabs.isEmpty {
            ScrollView(.horizontal) {
                HStack {
                    ForEach(tabs) { tab in
                        Button(tab.mode == .console ? l("Konsole", "Console") : tab.title) { dock.select(tab) }
                            .buttonStyle(.bordered)
                            .tint(tab.id == dock.selected(.vm(vm)) ? .accentColor : nil)
                            .accessibilityAddTraits(tab.id == dock.selected(.vm(vm)) ? .isSelected : [])
                            .accessibilityIdentifier("terminal.tab." + tab.title)
                    }
                }
            }
        }
    }
}

struct WindowTerminals: View {
    @Environment(\.language) private var l
    let dock: TerminalDock
    let selected: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let tab = dock.tabs.first(where: { $0.id == selected }) {
                HStack {
                    Text(status(tab.session)).textSelection(.enabled)
                        .accessibilityIdentifier("terminal.status")
                    Spacer()
                    Button(l("Tab schließen", "Close tab"), systemImage: "xmark") { dock.remove(tab) }
                        .accessibilityIdentifier("terminal.remove")
                }
                .font(.callout)
                .padding(.horizontal)
            }
            // Keep each WebView mounted in the same slot through VM, log and tab
            // changes. xterm owns its scrollback and incremental UTF-8 decoder.
            ZStack {
                ForEach(dock.tabs) { tab in
                    NativeToolView(session: tab.session, language: l, active: selected == tab.id)
                        .accessibilityHidden(selected != tab.id)
                        .allowsHitTesting(selected == tab.id)
                }
            }
        }
        .frame(height: selected == nil ? 0 : nil)
        .clipped()
        .accessibilityHidden(selected == nil)
    }

    private func status(_ session: NativeToolSession) -> String {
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
