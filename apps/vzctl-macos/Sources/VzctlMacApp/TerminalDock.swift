import NativeToolsKit
import SwiftUI

@MainActor @Observable
final class TerminalDock {
    struct Tab: Identifiable {
        let session: NativeToolSession
        let mode: TerminalMode
        let title: String
        var id: UUID { session.sessionID }
    }

    private let windowID = UUID()
    private(set) var tabs: [Tab] = []
    private var selection: [String: UUID] = [:]
    private var shellNumber = 0

    func selected(_ vm: String?) -> UUID? { vm.flatMap { selection[$0] } }
    func select(_ tab: Tab) { selection[tab.session.scopeID] = tab.id }
    func showLogs(_ vm: String) { selection.removeValue(forKey: vm) }

    func open(_ mode: TerminalMode, on vm: String) {
        if mode == .console, let previous = tabs.first(where: { $0.mode == .console && $0.session.scopeID == vm }) {
            if !previous.session.closed { select(previous); return }
            remove(previous)
        }
        let session = NativeToolSession(terminal: mode, windowID: windowID, vmID: vm)
        if mode == .shell { shellNumber += 1 }
        let tab = Tab(session: session, mode: mode, title: mode == .console ? "Konsole" : "Shell \(shellNumber)")
        tabs.append(tab)
        select(tab)
    }

    func remove(_ tab: Tab) {
        tab.session.close()
        tabs.removeAll { $0.id == tab.id }
        let vm = tab.session.scopeID
        if selected(vm) == tab.id { selection[vm] = tabs.last { $0.session.scopeID == vm }?.id }
    }

    func close() {
        for tab in tabs { tab.session.close() }
        tabs.removeAll()
        selection.removeAll()
    }
}

struct TerminalActions: View {
    let dock: TerminalDock
    let vm: String
    let running: Bool

    var body: some View {
        HStack {
            Button("Live-Logs") { dock.showLogs(vm) }
                .accessibilityIdentifier("terminal.logs")
            Button("Konsole öffnen") { dock.open(.console, on: vm) }
                .accessibilityIdentifier("terminal.console")
                .disabled(!running)
            Button("Shell öffnen") { dock.open(.shell, on: vm) }
                .accessibilityIdentifier("terminal.shell")
                .disabled(!running)
        }
        .buttonStyle(.bordered)

        let tabs = dock.tabs.filter { $0.session.scopeID == vm }
        if !tabs.isEmpty {
            ScrollView(.horizontal) {
                HStack {
                    ForEach(tabs) { tab in
                        Button(tab.title) { dock.select(tab) }
                            .buttonStyle(.bordered)
                            .tint(tab.id == dock.selected(vm) ? .accentColor : nil)
                            .accessibilityAddTraits(tab.id == dock.selected(vm) ? .isSelected : [])
                            .accessibilityIdentifier("terminal.tab." + tab.title)
                    }
                }
            }
        }
    }
}

struct WindowTerminals: View {
    let dock: TerminalDock
    let vm: String?

    var body: some View {
        let selected = dock.selected(vm)
        VStack(alignment: .leading, spacing: 4) {
            if let tab = dock.tabs.first(where: { $0.id == selected }) {
                HStack {
                    Text(status(tab.session)).textSelection(.enabled)
                        .accessibilityIdentifier("terminal.status")
                    Spacer()
                    Button("Tab schließen", systemImage: "xmark") { dock.remove(tab) }
                        .accessibilityIdentifier("terminal.remove")
                }
                .font(.callout)
                .padding(.horizontal)
            }
            // Keep each WebView mounted in the same slot through VM, log and tab
            // changes. xterm owns its scrollback and incremental UTF-8 decoder.
            ZStack {
                ForEach(dock.tabs) { tab in
                    NativeToolView(session: tab.session, active: selected == tab.id)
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
        if let error = session.error { return error }
        if let code = session.exitStatus { return "Beendet (\(code))" }
        if session.closed { return "Getrennt" }
        return session.connected ? "Verbunden" : "Verbindung wird geöffnet …"
    }
}
