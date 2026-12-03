import SupervisorKit
import SwiftUI

/// Networks and machines as one sortable, keyboard-operable table.
struct TopologyListView: View {
    struct Row: Identifiable {
        let id: TopologyElement
        let kind, name, address, details, problem: String
        let severity: TopologyIssue.Severity?
    }

    @Bindable var model: TopologyEditorModel
    let document: TopologyDocument
    let states: [String: ProjectVM]
    let openVM: (String) -> Void
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l
    @State private var order = [KeyPathComparator(\Row.kind), KeyPathComparator(\Row.name)]

    private var rows: [Row] {
        let networks = document.networks.map { network in
            row(.network(network.name), l("Netz", "Network"), network.cidr,
                [network.isDocker ? "Docker" : "vmnet", TopologyStyle.internet(network.name, in: document, l),
                 TopologyStyle.ruleCount(network.name, in: document, l)].joined(separator: " · "))
        }
        let vms = document.vms.map { vm in
            let state = states[document.project + "/" + vm.name] ?? states[model.project.id + "/" + vm.name] ?? states[vm.name]
            return row(.vm(vm.name), "VM", vm.nics.map { "\($0.network) \($0.ip)" }.joined(separator: ", "),
                       ([state.map { $0.topologyLabel(l) }] + vm.roles + [vm.cpus.map { "\($0) vCPU" }, vm.memory]).compactMap { $0 }.joined(separator: " · "))
        }
        return networks + vms
    }

    private func row(_ element: TopologyElement, _ kind: String, _ address: String, _ details: String) -> Row {
        let issues = model.issues.filter { $0.element == element }
        return Row(id: element, kind: kind, name: element.name, address: address, details: details,
                   problem: issues.map { $0.message.text(l) }.joined(separator: " · "), severity: issues.first?.severity)
    }

    var body: some View {
        Table(rows.sorted(using: order), selection: $model.selection, sortOrder: $order) {
            TableColumn("Name", value: \.name) { row in
                Label(row.name, systemImage: TopologyStyle.symbol(row.id, in: document))
                    .accessibilityLabel(row.kind + " " + row.name)
                    .accessibilityIdentifier("topology.node." + row.id.id)
            }
            .width(min: 80, ideal: 105)
            TableColumn(l("Art", "Kind"), value: \.kind).width(min: 40, ideal: 50, max: 70)
            TableColumn(l("Adresse", "Address"), value: \.address) { row in
                Text(row.address).font(.body.monospaced()).lineLimit(1).truncationMode(.middle).help(row.address)
            }
            .width(min: 100, ideal: 170)
            TableColumn(l("Eigenschaften", "Details"), value: \.details) { row in
                Text(row.details).foregroundStyle(.secondary).lineLimit(1).help(row.details)
            }
            .width(min: 70, ideal: 140)
            TableColumn(l("Prüfung", "Check"), value: \.problem) { row in
                if let severity = row.severity {
                    Label(row.problem, systemImage: severity == .error ? "exclamationmark.octagon.fill"
                          : severity == .warning ? "exclamationmark.triangle.fill" : "info.circle")
                        .foregroundStyle(severity == .error ? palette.danger : severity == .warning ? palette.warning : palette.muted)
                        .lineLimit(1).help(row.problem)
                } else {
                    Image(systemName: "checkmark").foregroundStyle(palette.positive).accessibilityLabel(l("In Ordnung", "OK"))
                }
            }
            .width(min: 40, ideal: 70)
        }
        .scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: TopologyElement.self) { elements in
            if elements.count == 1, case let .vm(name)? = elements.first {
                Button(l("VM öffnen", "Open VM")) { openVM(name) }
            }
            if elements.count == 1, let element = elements.first {
                Button(l("Umbenennen", "Rename")) { model.reveal(element); model.focusName() }
            }
            if !elements.isEmpty {
                Divider()
                Button(l("Löschen …", "Delete…"), role: .destructive) { model.requestDeletion(elements.sorted { $0.id < $1.id }) }
            }
        } primaryAction: { elements in
            guard elements.count == 1, let element = elements.first else { return }
            if case let .vm(name) = element { openVM(name) } else { model.reveal(element) }
        }
        .accessibilityLabel(l("Netze und VMs", "Networks and VMs"))
        .accessibilityIdentifier("topology.list")
    }
}
