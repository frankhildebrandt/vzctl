import SupervisorKit
import SwiftUI

struct WorkspaceDetail: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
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
                    Label(l("Virtuelle Maschinen", "Virtual machines"), systemImage: "desktopcomputer")
                        .font(.title.bold()).accessibilityAddTraits(.isHeader)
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
                                Image(systemName: "desktopcomputer")
                                    .foregroundStyle(palette.accent)
                                    .padding(7)
                                    .background(palette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                                    .accessibilityHidden(true)
                                Text(model.selectedProject == nil ? vm.id : vm.name).fontWeight(.medium)
                                Spacer()
                                stateBadge(vm)
                                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                            .padding(.vertical, 5)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("workspace.vm." + vm.id)
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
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
                Text(id).font(.title.bold()).textSelection(.enabled).accessibilityAddTraits(.isHeader)
                Spacer()
                VMManagementButton(model: model, client: client, vmID: id).id(id)
            }
            if let vm {
                HStack(spacing: 16) {
                    stateBadge(vm)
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
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel()
        .padding(.horizontal, 20).padding(.vertical, 10)
        LoadStatus(state: model.detailState)
        Divider()
        if terminals.selected(.vm(id)) == nil {
            VMLogView(model: model, vm: vm, l: l.callAsFunction).id(id)
        }
    }

    private func stateBadge(_ vm: ProjectVM) -> some View {
        let style: (String, Color) = switch vm.present ? vm.state : "absent" {
        case "running": ("play.circle.fill", palette.positive)
        case "stopped": ("pause.circle", palette.muted)
        case "failed": ("exclamationmark.triangle.fill", palette.danger)
        case "starting", "stopping": ("clock", palette.accent)
        default: ("circle.dashed", palette.muted)
        }
        return WorkspaceStatusPill(title: vm.stateLabel(l), symbol: style.0, color: style.1)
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
