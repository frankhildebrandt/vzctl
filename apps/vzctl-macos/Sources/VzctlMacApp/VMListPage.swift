import SupervisorKit
import SwiftUI

/// All VMs of the host grouped by project, or the VMs of one project. A row
/// opens the VM; power and sessions sit in its context and ellipsis menus.
struct VMListPage: View {
    @Environment(\.language) private var l
    let model: ProjectWindowModel
    let terminals: TerminalDock
    let client: SupervisorClient
    let power: VMPower
    @Binding var query: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: model.selectedProject == nil ? l("Alle VMs", "All VMs") : l("Virtuelle Maschinen", "Virtual machines"),
                       symbol: WorkspaceSymbol.vm, detail: summary)
            if model.vms.count > 5 || !query.isEmpty {
                WorkspaceSearchField(prompt: l("VMs filtern", "Filter VMs"), text: $query, identifier: "workspace.vm-filter")
                    .frame(maxWidth: 260)
                    .padding(.horizontal, 20).padding(.bottom, 12)
            }
            LoadStatus(state: model.inventoryState)
            content
        }
        .toolbar { pageActions }
    }

    @ToolbarContentBuilder private var pageActions: some ToolbarContent {
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            VMCreateButton(model: model, client: client)
                .help(l("VM erstellen …", "Create VM…"))
                .id(model.selectedProject?.id)
        }
    }

    @ViewBuilder private var content: some View {
        if model.vms.isEmpty && model.inventoryState == .ready {
            ContentUnavailableView {
                Label(l("Keine virtuellen Maschinen", "No virtual machines"), systemImage: WorkspaceSymbol.vm)
            } description: {
                Text(model.selectedProject == nil
                    ? l("Öffne ein Projekt oder lege eine einzelne VM an.", "Open a project or create a standalone VM.")
                    : l("Lege eine VM an. Sie wird in hypernetwork.config.yaml eingetragen und mit Up gestartet.",
                        "Create a VM. It is added to hypernetwork.config.yaml and started by Up."))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if rows.isEmpty && !query.isEmpty {
            ContentUnavailableView.search(text: query).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(groups, id: \.name) { group in
                        WorkspaceListPanel(title: title(of: group.name)) {
                            ForEach(group.vms) { row($0) }
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 20)
            }
            .accessibilityIdentifier("workspace.vm-list")
        }
    }

    private var summary: String? {
        guard !model.vms.isEmpty else { return nil }
        let running = model.vms.count(where: \.isRunning)
        return l("\(running) von \(model.vms.count) laufen", "\(running) of \(model.vms.count) running")
    }

    private var rows: [ProjectVM] {
        let words = query.split(separator: " ")
        guard !words.isEmpty else { return model.vms }
        return model.vms.filter { vm in
            words.allSatisfy { vm.id.localizedStandardContains($0) || vm.stateLabel(l).localizedStandardContains($0) }
        }
    }

    /// The host list groups by runtime namespace, the project list is flat.
    private var groups: [(name: String, vms: [ProjectVM])] {
        guard model.selectedProject == nil else { return [("", rows)] }
        let byName = Dictionary(grouping: rows) { vm in
            vm.id.contains("/") ? String(vm.id.prefix(while: { $0 != "/" })) : ""
        }
        return byName.keys.sorted { $0.isEmpty ? false : $1.isEmpty ? true : $0.localizedStandardCompare($1) == .orderedAscending }
            .map { ($0, byName[$0] ?? []) }
    }

    /// Section titles only appear on the host list; standalone VMs get their own.
    private func title(of group: String) -> String? {
        guard model.selectedProject == nil, !(group.isEmpty && groups.count == 1) else { return nil }
        return group.isEmpty ? l("Ohne Projekt", "No project") : group
    }

    private func row(_ vm: ProjectVM) -> some View {
        WorkspaceListRow(identifier: "workspace.vm." + vm.id, open: { model.selectVM(vm.id) }) {
            HStack(spacing: 10) {
                WorkspaceRowSymbol(symbol: WorkspaceSymbol.vm)
                Text(verbatim: vm.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if power.busy.contains(vm.id) { ProgressView().controlSize(.small) }
                VMStatePill(vm: vm)
            }
        } actions: {
            VMMenuItems(vm: vm, power: power, open: { model.selectVM(vm.id) }, shell: { openShell(vm) }, console: {
                model.selectVM(vm.id)
                terminals.openConsole(on: vm.id)
            })
        }
    }

    private func openShell(_ vm: ProjectVM) {
        model.selectVM(vm.id)
        terminals.openShell(on: vm.id)
    }
}

/// The state of one VM as a coloured pill, shared by list rows and the detail heading.
struct VMStatePill: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let vm: ProjectVM

    var body: some View {
        WorkspaceStatusPill(title: vm.stateLabel(l), symbol: vm.stateSymbol(), color: vm.stateColor(palette))
            .help(vm.storage?.remedy?.text(l) ?? "")
    }
}

extension ProjectVM {
    func stateColor(_ palette: WorkspacePalette) -> Color {
        if storage?.problem != nil { return palette.warning }
        return switch present ? state : "absent" {
        case "running": palette.positive
        case "failed": palette.danger
        case "starting", "stopping": palette.accent
        default: palette.muted
        }
    }
}
