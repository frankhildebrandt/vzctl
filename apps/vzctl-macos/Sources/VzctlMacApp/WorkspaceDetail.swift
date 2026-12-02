import SupervisorKit
import SwiftUI

struct WorkspaceDetail: View {
    @Environment(\.language) private var l
    let model: ProjectWindowModel
    let terminals: TerminalDock
    let client: SupervisorClient

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let vmID = model.selectedVMID {
                Button {
                    model.selectVM(nil)
                } label: {
                    Label(l("Zur VM-Liste", "Back to VMs"), systemImage: "chevron.backward")
                }
                .buttonStyle(.borderless)
                .padding([.top, .horizontal], 20)
                .accessibilityIdentifier("workspace.back")
                vmDetail(vmID)
            } else {
                HStack {
                    Text(l("Virtuelle Maschinen", "Virtual machines")).font(.title2.bold())
                    Spacer()
                    VMManagementButton(model: model, client: client, vmID: nil)
                        .id(model.selectedProject?.id)
                }.padding(20)
                LoadStatus(state: model.inventoryState)
                if model.vms.isEmpty && model.inventoryState == .ready {
                    ContentUnavailableView(l("Keine virtuellen Maschinen", "No virtual machines"), systemImage: "desktopcomputer")
                } else {
                    List(model.vms, id: \.id) { vm in
                        Button {
                            model.selectVM(vm.id)
                        } label: {
                            HStack {
                                Label(model.selectedProject == nil ? vm.id : vm.name, systemImage: "desktopcomputer")
                                Spacer()
                                Text(vm.stateLabel(l)).foregroundStyle(.secondary)
                                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                            .padding(.vertical, 5)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("workspace.vm." + vm.id)
                    }
                    .listStyle(.inset)
                    .accessibilityIdentifier("workspace.vm-list")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func vmDetail(_ id: String) -> some View {
        let vm = model.inspection?.vm ?? model.vms.first { $0.id == id }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(id).font(.title2.bold()).textSelection(.enabled)
                Spacer()
                VMManagementButton(model: model, client: client, vmID: id).id(id)
            }
            if let vm {
                HStack(spacing: 16) {
                    Text(vm.stateLabel(l))
                    if let cpus = model.inspection?.cpus { Text("\(cpus) vCPU") }
                    if let memory = model.inspection?.memoryMiB { Text("\(memory) MiB") }
                }
                .foregroundStyle(.secondary)
            }
            if let ips = model.inspection?.ips, !ips.isEmpty {
                Text(ips.joined(separator: " · ")).font(.body.monospaced()).textSelection(.enabled)
            }
            if let inspection = model.inspection {
                if vm?.state != "stopped", let agentError = inspection.agentError {
                    Label(agentError, systemImage: "exclamationmark.triangle")
                        .textSelection(.enabled)
                }
                ForEach(Array(inspection.warnings.filter { $0 != inspection.agentError }.enumerated()),
                        id: \.offset) { _, warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .textSelection(.enabled)
                }
            }
            TerminalActions(dock: terminals, vm: id, running: vm?.present == true && vm?.state == "running")
        }
        .padding(20)
        LoadStatus(state: model.detailState)
        Divider()
        if terminals.selected(.vm(id)) == nil {
            logs(vm)
        }
    }

    @ViewBuilder private func logs(_ vm: ProjectVM?) -> some View {
        HStack(spacing: 12) {
            Text(l("Live-Logs", "Live logs")).font(.headline)
            ScrollView(.horizontal) {
                HStack {
                    ForEach(model.sources, id: \.id) { source in
                        Button(source.name) { model.selectSource(source.name) }
                            .buttonStyle(.bordered)
                            .tint(model.selectedSource == source.name ? .accentColor : nil)
                            .accessibilityAddTraits(model.selectedSource == source.name ? .isSelected : [])
                            .accessibilityIdentifier("workspace.source." + source.name)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        LoadStatus(state: model.logState)
        if model.selectedSource != nil {
            LiveLogList(lines: model.lines)
        } else if model.detailState == .ready {
            if let vm, !vm.present {
                ContentUnavailableView(l("VM ist noch nicht angelegt", "VM has not been created"), systemImage: "desktopcomputer")
            } else if vm?.state == "stopped" {
                ContentUnavailableView(l("VM ist gestoppt", "VM is stopped"), systemImage: "pause.circle")
            } else {
                ContentUnavailableView(l("Keine Logquelle verfügbar", "No log source available"), systemImage: "text.alignleft")
            }
        }
    }
}

private struct LiveLogList: View {
    let lines: [GuestLogLine]

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(lines, id: \.id) { line in
                        Text(verbatim: line.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .font(.system(.body, design: .monospaced))
                .padding(.horizontal, 20)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: lines.last?.id) { _, last in
                if let last { reader.scrollTo(last, anchor: .bottom) }
            }
            .accessibilityIdentifier("workspace.log")
        }
    }
}

private struct LoadStatus: View {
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
