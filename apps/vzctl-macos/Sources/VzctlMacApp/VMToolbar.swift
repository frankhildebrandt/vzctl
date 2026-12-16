import SupervisorKit
import SwiftUI

/// Title bar actions of the selected VM: power and new sessions. Sections and
/// terminals add their own items while they are visible.
struct VMToolbar: ToolbarContent {
    let l: NativeLanguage
    let vm: ProjectVM
    let power: VMPower
    let dock: TerminalDock

    var body: some ToolbarContent {
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            if power.busy.contains(vm.id) { ProgressView().controlSize(.small) }
            ForEach(vm.powerActions, id: \.self) { action in
                Button(action.menuLabel(l), systemImage: action.symbol) { power.request(action, vm: vm.id) }
                    .disabled(power.busy.contains(vm.id))
                    .help(action.menuLabel(l))
                    .accessibilityIdentifier("vm." + action.rawValue)
            }
        }
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            VMDisplayButton(vm: vm, power: power)
            Button(l("Konsole", "Console"), systemImage: "apple.terminal") { dock.openConsole(on: vm.id) }
                .help(l("Serielle Konsole öffnen (⇧⌘T)", "Open serial console (⇧⌘T)"))
                .accessibilityIdentifier("terminal.console")
                .disabled(!vm.isRunning)
            Button(l("Neue Shell", "New shell"), systemImage: "plus.rectangle.on.rectangle") { dock.openShell(on: vm.id) }
                .help(l("Neue Shell im Gast (⌘T)", "New guest shell (⌘T)"))
                .accessibilityIdentifier("terminal.shell")
                .disabled(!vm.isRunning || !dock.canOpenShell(on: vm.id))
        }
    }
}

struct VMDisplayButton: View {
    @Environment(\.language) private var l
    let vm: ProjectVM
    let power: VMPower

    var body: some View {
        if vm.graphics {
            Button(l("Bildschirm öffnen", "Open display"), systemImage: "display") {
                power.openDisplay(vm: vm.id)
            }
            .help(l("Grafische Konsole öffnen", "Open graphical display"))
            .disabled(!vm.isRunning || power.busy.contains(vm.id))
            .accessibilityIdentifier("vm.display")
        }
    }
}
