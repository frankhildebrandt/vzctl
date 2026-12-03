import SupervisorKit
import SwiftUI

/// The areas of one VM. Live keeps logs and terminals together.
enum VMSection: String, CaseIterable {
    case live, overview, mounts, services, serial, inspect

    func label(_ l: NativeLanguage) -> String {
        switch self {
        case .live: l("Logs & Terminal", "Logs & terminal")
        case .overview: l("Übersicht", "Overview")
        case .mounts: "Mounts"
        case .services: l("Dienste", "Services")
        case .serial: l("Serielles Log", "Serial log")
        case .inspect: "Inspect"
        }
    }

    var identifier: String {
        switch self {
        case .live: "vm.manage.close"
        case .overview: "vm.manage"
        default: "vm.section." + rawValue
        }
    }
}

struct WorkspaceDetail: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let model: ProjectWindowModel
    let terminals: TerminalDock
    let client: SupervisorClient
    let power: VMPower
    @Binding var section: VMSection
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let vmID = model.selectedVMID { vmDetail(vmID) } else { list }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(palette.canvas)
    }

    // MARK: List

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: model.selectedProject == nil ? l("Alle VMs", "All VMs") : l("Virtuelle Maschinen", "Virtual machines"),
                       symbol: "desktopcomputer", detail: summary) {
                if model.vms.count > 5 {
                    TextField(l("VMs filtern", "Filter VMs"), text: $query)
                        .textFieldStyle(.roundedBorder).frame(width: 170)
                        .accessibilityIdentifier("workspace.vm-filter")
                }
                VMCreateButton(model: model, client: client).id(model.selectedProject?.id)
            }
            LoadStatus(state: model.inventoryState)
            if model.vms.isEmpty && model.inventoryState == .ready {
                ContentUnavailableView {
                    Label(l("Keine virtuellen Maschinen", "No virtual machines"), systemImage: "desktopcomputer")
                } description: {
                    Text(model.selectedProject == nil
                        ? l("Öffne ein Projekt oder lege eine einzelne VM an.", "Open a project or create a standalone VM.")
                        : l("Lege eine VM an. Sie wird in hypernetwork.config.yaml eingetragen und mit Up gestartet.",
                            "Create a VM. It is added to hypernetwork.config.yaml and started by Up."))
                }
                .frame(maxHeight: .infinity)
            } else if rows.isEmpty && !query.isEmpty {
                ContentUnavailableView.search(text: query).frame(maxHeight: .infinity)
            } else {
                List {
                    ForEach(groups, id: \.name) { group in
                        if group.name.isEmpty && groups.count == 1 {
                            ForEach(group.vms, id: \.id) { row($0) }
                        } else {
                            Section(group.name.isEmpty ? l("Ohne Projekt", "No project") : group.name) {
                                ForEach(group.vms, id: \.id) { row($0) }
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .accessibilityIdentifier("workspace.vm-list")
            }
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

    private func row(_ vm: ProjectVM) -> some View {
        HStack(spacing: 8) {
            Button { model.selectVM(vm.id) } label: {
                HStack {
                    Image(systemName: "desktopcomputer")
                        .foregroundStyle(vm.isRunning ? palette.positive : palette.muted)
                        .padding(7)
                        .background((vm.isRunning ? palette.positive : palette.muted).opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityHidden(true)
                    Text(model.selectedProject == nil ? vm.id : vm.name).fontWeight(.medium)
                    Spacer()
                    stateBadge(vm)
                }
                .contentShape(Rectangle())
                .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("workspace.vm." + vm.id)
            HStack(spacing: 2) {
                if vm.isRunning {
                    icon(l("Shell in \(vm.name) öffnen", "Open shell on \(vm.name)"), "terminal") { openShell(vm) }
                }
                ForEach(vm.powerActions.filter { $0 != .restart }, id: \.self) { action in
                    icon(vm.name + ": " + action.menuLabel(l), action.symbol) { power.request(action, vm: vm.id) }
                        .disabled(power.busy.contains(vm.id))
                }
            }
            .frame(width: 60, alignment: .trailing)
        }
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        .contextMenu {
            VMMenuItems(vm: vm, power: power, open: { model.selectVM(vm.id) }, shell: { openShell(vm) }, console: {
                model.selectVM(vm.id)
                terminals.openConsole(on: vm.id)
            })
        }
    }

    private func icon(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly).buttonStyle(.borderless).help(title)
            .frame(width: 26, height: 24)
    }

    private func openShell(_ vm: ProjectVM) {
        model.selectVM(vm.id)
        terminals.openShell(on: vm.id)
    }

    // MARK: Detail

    @ViewBuilder private func vmDetail(_ id: String) -> some View {
        let vm = model.inspection.flatMap { $0.vm.id == id ? $0.vm : nil } ?? model.vms.first { $0.id == id }
        VStack(alignment: .leading, spacing: 10) {
            Button {
                model.selectVM(nil)
            } label: {
                Label(l("Zur VM-Liste", "Back to VMs"), systemImage: "chevron.backward")
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("workspace.back")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { title(id, vm); Spacer(minLength: 12); powerButtons(vm) }
                VStack(alignment: .leading, spacing: 8) { title(id, vm); powerButtons(vm) }
            }
            if let vm { facts(vm) }
            if let inspection = model.inspection {
                if vm?.state != "stopped", let agentError = inspection.agentError {
                    Label(agentError, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(palette.warning).textSelection(.enabled)
                }
                ForEach(Array(inspection.warnings.filter { $0 != inspection.agentError }.enumerated()),
                        id: \.offset) { _, warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(palette.warning).textSelection(.enabled)
                }
            }
            tabs
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20).padding(.top, 14)
        LoadStatus(state: model.detailState)
        Divider()
        if section == .live {
            VStack(alignment: .leading, spacing: 8) {
                TerminalActions(dock: terminals, vm: id, running: vm?.isRunning == true)
            }
            .padding(.horizontal, 20).padding(.vertical, 8)
            if terminals.selected(.vm(id)) == nil {
                VMLogView(model: model, vm: vm, l: l.callAsFunction).id(id)
            }
        } else {
            VMManagement(model: model, client: client, id: id, project: model.selectedProject, section: $section).id(id)
        }
    }

    private func title(_ id: String, _ vm: ProjectVM?) -> some View {
        HStack(spacing: 10) {
            Text(id).font(.title2.bold()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
            if let vm { stateBadge(vm) }
        }
    }

    @ViewBuilder private func powerButtons(_ vm: ProjectVM?) -> some View {
        if let vm {
            HStack(spacing: 8) {
                if power.busy.contains(vm.id) { ProgressView().controlSize(.small) }
                ForEach(vm.powerActions, id: \.self) { action in
                    let button = Button(action.menuLabel(l), systemImage: action.symbol) { power.request(action, vm: vm.id) }
                        .disabled(power.busy.contains(vm.id))
                        .accessibilityIdentifier("vm." + action.rawValue)
                    if action == .start { button.buttonStyle(.borderedProminent) } else { button.buttonStyle(.bordered) }
                }
            }
            .fixedSize()
        }
    }

    private func facts(_ vm: ProjectVM) -> some View {
        HStack(spacing: 16) {
            if let cpus = model.inspection?.cpus { Text("\(cpus) vCPU") }
            if let memory = model.inspection?.memoryMiB { Text("\(memory) MiB") }
            if let ips = model.inspection?.ips, !ips.isEmpty {
                HStack(spacing: 4) {
                    Text(ips.joined(separator: " · ")).font(.body.monospaced()).textSelection(.enabled)
                    icon(l("IP-Adresse kopieren", "Copy IP address"), "doc.on.doc") { ProjectFolder.copy(ips[0]) }
                }
            }
        }
        .foregroundStyle(palette.muted)
    }

    private var tabs: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(VMSection.allCases, id: \.self) { item in
                    Button { section = item } label: {
                        Text(item.label(l))
                            .fontWeight(section == item ? .semibold : .regular)
                            .foregroundStyle(section == item ? palette.accent : palette.muted)
                            .padding(.horizontal, 7).padding(.vertical, 7)
                            .overlay(alignment: .bottom) {
                                Rectangle().fill(section == item ? palette.accent : .clear).frame(height: 2)
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(section == item ? .isSelected : [])
                    .accessibilityIdentifier(item.identifier)
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func stateBadge(_ vm: ProjectVM) -> some View {
        let color: Color = switch vm.present ? vm.state : "absent" {
        case "running": palette.positive
        case "failed": palette.danger
        case "starting", "stopping": palette.accent
        default: palette.muted
        }
        return WorkspaceStatusPill(title: vm.stateLabel(l), symbol: vm.stateSymbol(), color: color)
    }
}

struct LoadStatus: View {
    @Environment(\.language) private var l
    let state: ProjectWindowState

    @ViewBuilder var body: some View {
        switch state {
        case .idle, .ready:
            EmptyView()
        case .loading:
            ProgressView().controlSize(.small).padding(.horizontal, 20).padding(.bottom, 8)
                .accessibilityLabel(l("Wird geladen", "Loading"))
        case .offline(let message):
            Label(l.message(message), systemImage: "bolt.horizontal.circle")
                .padding(.horizontal, 20).padding(.bottom, 8)
                .accessibilityIdentifier("workspace.offline")
        case .failed(let message):
            Label(l.message(message), systemImage: "exclamationmark.triangle")
                .padding(.horizontal, 20).padding(.bottom, 8)
        }
    }
}

extension ProjectVM {
    func stateLabel(_ l: NativeLanguage) -> String {
        guard present else { return l("Noch nicht angelegt", "Not created") }
        switch state {
        case "running": return l("Läuft", "Running")
        case "starting": return l("Startet", "Starting")
        case "stopping": return l("Stoppt", "Stopping")
        case "stopped": return l("Gestoppt", "Stopped")
        case "failed": return l("Fehlgeschlagen", "Failed")
        case "unknown": return l("Unbekannt", "Unknown")
        default: return state
        }
    }
}
