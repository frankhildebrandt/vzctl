import SupervisorKit
import SwiftUI

/// The fixed areas of one VM. Console and shell sessions follow as tabs.
enum VMSection: String, CaseIterable {
    case logs, overview, mounts, services, serial, inspect

    func label(_ l: NativeLanguage) -> String {
        switch self {
        case .logs: "Logs"
        case .overview: l("Übersicht", "Overview")
        case .mounts: l("Einbindungen", "Mounts")
        case .services: l("Dienste", "Services")
        case .serial: l("Serielles Log", "Serial log")
        case .inspect: l("Details", "Inspect")
        }
    }

    var identifier: String {
        switch self {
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
            if let vmID = model.selectedVMID {
                vmDetail(vmID)
            } else {
                VMListPage(model: model, terminals: terminals, client: client, power: power, query: $query)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(palette.canvas)
    }

    private func icon(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly).buttonStyle(.borderless).help(title)
            .frame(width: 26, height: 24)
    }

    // MARK: Detail

    @ViewBuilder private func vmDetail(_ id: String) -> some View {
        let vm = model.inspection.flatMap { $0.vm.id == id ? $0.vm : nil } ?? model.vms.first { $0.id == id }
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { heading(id, vm); Spacer(minLength: 12); metrics(id, vm) }
                VStack(alignment: .leading, spacing: 8) { heading(id, vm); metrics(id, vm) }
            }
            if let vm { facts(vm) }
            warnings
            VMDetailTabs(section: $section, dock: terminals, vm: id)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20).padding(.top, 14)
        .toolbar { if let vm { VMToolbar(l: l, vm: vm, power: power, dock: terminals) } }
        LoadStatus(state: model.detailState)
        Divider()
        // A selected session covers the section; the window renders it below.
        if terminals.selected(.vm(id)) == nil {
            if section == .logs {
                VMLogView(model: model, vm: vm, l: l.callAsFunction).id(id)
            } else {
                VMManagement(model: model, client: client, id: id, project: model.selectedProject, section: $section).id(id)
            }
        }
    }

    private func heading(_ id: String, _ vm: ProjectVM?) -> some View {
        PageHeading(title: id, symbol: WorkspaceSymbol.vm) { if let vm { stateBadge(vm) } }
    }

    /// Live samples need a running guest whose agent reports stats.
    @ViewBuilder private func metrics(_ id: String, _ vm: ProjectVM?) -> some View {
        if vm?.isRunning == true, model.inspection?.vm.id == id, model.inspection?.supports("stats") == true {
            VMMetricsStrip(client: client, vm: id)
        }
    }

    @ViewBuilder private var warnings: some View {
        if let inspection = model.inspection {
            if let remedy = inspection.vm.storage?.remedy {
                Label(remedy.text(l), systemImage: "externaldrive.badge.xmark")
                    .foregroundStyle(palette.warning).textSelection(.enabled)
            }
            if inspection.vm.state != "stopped", let agentError = inspection.agentError {
                Label(agentError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(palette.warning).textSelection(.enabled)
            }
            ForEach(Array(inspection.warnings.filter { $0 != inspection.agentError }.enumerated()),
                    id: \.offset) { _, warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(palette.warning).textSelection(.enabled)
            }
        }
    }

    private func facts(_ vm: ProjectVM) -> some View {
        HStack(spacing: 16) {
            if let cpus = model.inspection?.cpus { Text("\(cpus) vCPU") }
            if let memory = model.inspection?.memoryMiB { Text("\(memory) MiB") }
            if let ips = model.inspection?.ips, !ips.isEmpty {
                HStack(spacing: 4) {
                    Text(ips.joined(separator: " · ")).font(.body.monospaced()).textSelection(.enabled)
                    icon(l("IP-Adresse kopieren", "Copy IP Address"), "doc.on.doc") { ProjectFolder.copy(ips[0]) }
                }
            }
        }
        .foregroundStyle(palette.muted)
    }

    private func stateBadge(_ vm: ProjectVM) -> some View { VMStatePill(vm: vm) }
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
    /// A disk out of reach matters more than the run state.
    func stateLabel(_ l: NativeLanguage) -> String {
        if let problem = storage?.problem { return problem.text(l) }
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
