import SupervisorKit
import SwiftUI

struct WorkspaceDetail: View {
    let model: ProjectWindowModel
    let client: SupervisorClient

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let vmID = model.selectedVMID {
                Button {
                    model.selectVM(nil)
                } label: {
                    Label("Zur VM-Liste", systemImage: "chevron.backward")
                }
                .buttonStyle(.borderless)
                .padding([.top, .horizontal], 20)
                .accessibilityIdentifier("workspace.back")
                vmDetail(vmID)
            } else {
                HStack {
                    Text("Virtuelle Maschinen").font(.title2.bold())
                    Spacer()
                    VMManagementButton(model: model, client: client, vmID: nil)
                        .id(model.selectedProject?.id)
                }.padding(20)
                LoadStatus(state: model.inventoryState)
                if model.vms.isEmpty && model.inventoryState == .ready {
                    ContentUnavailableView("Keine virtuellen Maschinen", systemImage: "desktopcomputer")
                } else {
                    List(model.vms, id: \.id) { vm in
                        Button {
                            model.selectVM(vm.id)
                        } label: {
                            HStack {
                                Label(model.selectedProject == nil ? vm.id : vm.name, systemImage: "desktopcomputer")
                                Spacer()
                                Text(stateLabel(vm)).foregroundStyle(.secondary)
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
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func stateLabel(_ vm: ProjectVM) -> String {
        guard vm.present else { return "Noch nicht angelegt" }
        switch vm.state {
        case "running": return "Läuft"
        case "starting": return "Startet"
        case "stopped": return "Gestoppt"
        case "failed": return "Fehlgeschlagen"
        default: return vm.state
        }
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
                    Text(stateLabel(vm))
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
        }
        .padding(20)
        LoadStatus(state: model.detailState)
        Divider()
        HStack(spacing: 12) {
            Text("Live-Logs").font(.headline)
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
                ContentUnavailableView("VM ist noch nicht angelegt", systemImage: "desktopcomputer")
            } else if vm?.state == "stopped" {
                ContentUnavailableView("VM ist gestoppt", systemImage: "pause.circle")
            } else {
                ContentUnavailableView("Keine Logquelle verfügbar", systemImage: "text.alignleft")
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
    let state: ProjectWindowState

    @ViewBuilder var body: some View {
        switch state {
        case .idle, .ready:
            EmptyView()
        case .loading:
            ProgressView().controlSize(.small).padding(.horizontal, 20).padding(.bottom, 8)
                .accessibilityLabel("Wird geladen")
        case .offline(let message):
            Label(message, systemImage: "bolt.horizontal.circle")
                .padding(.horizontal, 20).padding(.bottom, 8)
                .accessibilityIdentifier("workspace.offline")
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .padding(.horizontal, 20).padding(.bottom, 8)
        }
    }
}
