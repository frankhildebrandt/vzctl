import SupervisorKit
import SwiftUI

/// One tab strip for a VM: the fixed sections, a divider, then the open
/// console and shell sessions. A selected session hides the section content.
struct VMDetailTabs: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    @Binding var section: VMSection
    let dock: TerminalDock
    let vm: String

    var body: some View {
        let scope = TerminalDock.Scope.vm(vm)
        let sessions = dock.tabs.filter { $0.scope == scope }
        let selectedSession = dock.selected(scope)
        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(VMSection.allCases, id: \.self) { item in
                    tab(item.label(l), selected: selectedSession == nil && section == item) {
                        section = item
                        dock.hideTerminal(on: vm)
                    }
                    .accessibilityIdentifier(item.identifier)
                }
                if !sessions.isEmpty {
                    Divider().frame(height: 18).padding(.horizontal, 8)
                    ForEach(sessions) { item in session(item, selected: item.id == selectedSession) }
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func session(_ item: TerminalDock.Tab, selected: Bool) -> some View {
        HStack(spacing: 2) {
            tab(item.mode == .console ? l("Konsole", "Console") : item.title,
                symbol: item.mode == .console ? "apple.terminal" : "terminal",
                selected: selected) { dock.select(item) }
                .opacity(item.session.closed ? 0.6 : 1)
                .accessibilityIdentifier("terminal.tab." + item.title)
            Button(l("Tab schließen", "Close tab"), systemImage: "xmark") { dock.remove(item) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).controlSize(.small)
                .foregroundStyle(palette.muted)
                .help(l("Tab schließen", "Close tab"))
                .accessibilityIdentifier("terminal.close." + item.title)
        }
        .padding(.trailing, 4)
        .contextMenu { Button(l("Tab schließen", "Close tab")) { dock.remove(item) } }
    }

    private func tab(_ title: String, symbol: String? = nil, selected: Bool,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let symbol { Label(title, systemImage: symbol) } else { Text(title) }
            }
            .fontWeight(selected ? .semibold : .regular)
            .foregroundStyle(selected ? palette.accent : palette.muted)
            .padding(.horizontal, 7).padding(.vertical, 7)
            .overlay(alignment: .bottom) {
                Rectangle().fill(selected ? palette.accent : .clear).frame(height: 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
