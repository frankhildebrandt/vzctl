import SupervisorKit
import SwiftUI

struct TopologyInspector: View {
    @Bindable var model: TopologyEditorModel
    let document: TopologyDocument
    let openVM: (String) -> Void
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l
    @State private var showsIssues = true

    var body: some View {
        Form {
            Section {
                Picker(l("Element", "Element"), selection: elementBinding) {
                    Text(model.pair.map { pairTitle($0) } ?? l("Übersicht", "Overview")).tag(TopologyElement?.none)
                    group(l("Netze", "Networks"), document.networks.map { .network($0.name) })
                    group("VMs", document.vms.map { .vm($0.name) })
                    group(l("Routen", "Routes"), document.routes.map { .route($0.name) })
                    group("Policies", document.policies.map { .policy($0.name) })
                }
                .accessibilityIdentifier("topology.element")
            }
            details
            if !model.issues.isEmpty { issues }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .disabled(model.saving)
        .background(palette.canvas)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l("Eigenschaften", "Inspector"))
        .accessibilityIdentifier("topology.inspector")
    }

    private var elementBinding: Binding<TopologyElement?> {
        Binding(get: { model.selected }, set: { model.select($0) })
    }

    private func group(_ title: String, _ elements: [TopologyElement]) -> some View {
        Section(title) { ForEach(elements) { Text($0.name).tag(Optional($0)) } }
    }

    private func pairTitle(_ pair: TopologyEditorModel.Pair) -> String {
        pair.source + " → " + (pair.target == "internet" ? "Internet" : pair.target)
    }

    @ViewBuilder private var details: some View {
        if let pair = model.pair {
            TopologyAccessEditor(model: model, document: document, pair: pair)
        } else if let element = model.selected {
            switch element {
            case .network(let name): if let network = document.network(name) { NetworkDetails(model: model, document: document, network: network) }
            case .vm(let name): if let vm = document.vm(name) { VMDetails(model: model, document: document, vm: vm, openVM: openVM) }
            case .route(let name): if let route = document.route(name) { RouteDetails(model: model, document: document, route: route) }
            case .policy(let name): if let policy = document.policy(name) { PolicyDetails(model: model, document: document, policy: policy) }
            case .internet: entrances
            }
        } else if model.selection.count > 1 {
            Section(l("\(model.selection.count) Elemente ausgewählt", "\(model.selection.count) elements selected")) {
                Button(l("Auswahl löschen …", "Delete selection…"), role: .destructive) { model.deleteSelection() }
                    .destructiveAction()
                    .accessibilityIdentifier("topology.delete-selection")
            }
        } else { overview }
    }

    private var overview: some View {
        Section(l("Projekt", "Project")) {
            LabeledContent(l("Netze", "Networks"), value: "\(document.networks.count)")
            LabeledContent("VMs", value: "\(document.vms.count)")
            LabeledContent(l("Routen", "Routes"), value: "\(document.routes.count)")
            LabeledContent(l("Regeln", "Rules"), value: "\(document.policies.reduce(0) { $0 + $1.allow.count })")
            Text(l("VM auf ein anderes Netz ziehen, um sie anzuschließen oder zu verschieben.",
                   "Drag a VM onto another network to attach or move it."))
                .font(.caption).foregroundStyle(palette.muted)
        }
    }

    private var entrances: some View {
        Section(l("Zugänge von außen", "Inbound access")) {
            if document.entrances.isEmpty { Text(l("Keine Zugänge", "No entrances")).foregroundStyle(palette.muted) }
            ForEach(document.entrances) { entrance in
                VStack(alignment: .leading, spacing: 2) {
                    Text(entrance.label).lineLimit(1).truncationMode(.middle).help(entrance.label)
                    if let vm = entrance.vm {
                        Button("→ \(vm):\(entrance.port)") { model.reveal(.vm(vm)) }.buttonStyle(.link)
                    } else { Text("→ " + entrance.port).foregroundStyle(palette.muted) }
                }
            }
            Text(l("Zugänge werden in hypernetwork.config.yaml unter ports und ingress festgelegt.",
                   "Entrances are declared in hypernetwork.config.yaml under ports and ingress."))
                .font(.caption).foregroundStyle(palette.muted)
        }
    }

    private var issues: some View {
        Section(isExpanded: $showsIssues) {
            ForEach(model.issues) { issue in TopologyIssueRow(model: model, issue: issue) }
        } header: {
            Text(l("Prüfung (\(model.issues.count))", "Checks (\(model.issues.count))"))
        }
    }
}

struct TopologyIssueRow: View {
    let model: TopologyEditorModel
    let issue: TopologyIssue
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        Button { if let element = issue.element { model.reveal(element) } } label: {
            Label {
                Text(issue.message.text(l)).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: symbol).foregroundStyle(color)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(severity + ": " + issue.message.text(l))
        .accessibilityIdentifier("topology.issue." + issue.id)
    }

    private var symbol: String {
        switch issue.severity {
        case .error: "exclamationmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle"
        }
    }
    private var color: Color {
        switch issue.severity {
        case .error: palette.danger
        case .warning: palette.warning
        case .info: palette.muted
        }
    }
    private var severity: String {
        switch issue.severity {
        case .error: l("Fehler", "Error")
        case .warning: l("Warnung", "Warning")
        case .info: l("Hinweis", "Note")
        }
    }
}

// MARK: - Fields

/// Commits on Return or when the focus leaves; invalid text stays with its error.
struct TopologyTextField: View {
    let model: TopologyEditorModel
    let field: TopologyField
    let label: String
    let stored: String
    var prompt = ""
    var monospaced = false
    let apply: (String) throws -> Void
    @FocusState private var focused: Bool
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            TextField(text: Binding(
                get: { model.text(of: field, stored: stored) },
                set: { model.type($0, in: field, stored: stored, apply: apply) }
            ), prompt: prompt.isEmpty ? nil : Text(prompt)) { Text(label).font(.body) }
            .font(monospaced ? .body.monospaced() : .body)
            .focused($focused)
            .onSubmit { model.commit(field) }
            .onExitCommand { model.discard(field); focused = false }
            .onChange(of: focused) { _, now in if !now { model.commit(field) } }
            if let error = model.error(of: field) {
                Text(error.text(l)).font(.caption).foregroundStyle(palette.danger)
                    .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: model.nameFocusRequest) { if field.key == "name" { focused = true } }
    }
}

private struct NameField: View {
    let model: TopologyEditorModel
    let element: TopologyElement

    var body: some View {
        TopologyTextField(model: model, field: .init(element: element, key: "name"), label: "Name", stored: element.name) {
            try model.rename(element, to: $0)
        }
        .accessibilityIdentifier("topology.name")
    }
}

private struct DeleteSection: View {
    let model: TopologyEditorModel
    let element: TopologyElement
    @Environment(\.language) private var l

    var body: some View {
        Section {
            Button(role: .destructive) { model.requestDeletion([element]) } label: {
                Label(l("\(TopologyStyle.kind(element, l)) löschen …", "Delete \(TopologyStyle.kind(element, l))…"), systemImage: "trash")
            }
            .disabled(!model.canEdit)
            .destructiveAction()
            .accessibilityIdentifier("topology.delete")
        }
    }
}

private struct ElementLink: View {
    let model: TopologyEditorModel
    let element: TopologyElement
    let detail: String
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        Button { model.reveal(element) } label: {
            HStack {
                Label(element.name, systemImage: TopologyStyle.symbol(element, in: model.document)).lineLimit(1)
                Spacer()
                Text(detail).foregroundStyle(palette.muted).font(.callout.monospaced()).lineLimit(1)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(palette.muted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Values that are no longer declared stay visible until they are changed.
struct TopologyNamePicker: View {
    let title: String
    let options: [String]
    @Binding var selection: String
    @Environment(\.language) private var l

    var body: some View {
        Picker(title, selection: $selection) {
            if !options.contains(selection) { Text(l("\(selection) (fehlt)", "\(selection) (missing)")).tag(selection) }
            ForEach(options, id: \.self) { Text($0 == "internet" ? "Internet" : $0).tag($0) }
        }
    }
}

// MARK: - Details

private struct NetworkDetails: View {
    let model: TopologyEditorModel
    let document: TopologyDocument
    let network: TopologyDocument.Network
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    private var element: TopologyElement { .network(network.name) }

    private func update(_ changes: TopologyDocument.NetworkChanges) { model.change { try $0.updateNetwork(network.name, changes) } }

    var body: some View {
        Section {
            NameField(model: model, element: element)
            TopologyTextField(model: model, field: .init(element: element, key: "cidr"), label: "CIDR", stored: network.cidr, monospaced: true) { text in
                let name = network.name
                let cidr = text.trimmingCharacters(in: .whitespaces)
                guard TopologyDocument.isValidCIDR(cidr) else { throw NativeMessage("Ungültiges CIDR \(cidr)", "Invalid CIDR \(cidr)") }
                try model.edit { try $0.updateNetwork(name, .init(cidr: cidr)) }
            }
            .accessibilityIdentifier("topology.cidr")
            Picker("Backend", selection: Binding(get: { network.backend }, set: { update(.init(backend: $0)) })) {
                Text("vmnet").tag("vmnet")
                Text("Docker").tag("docker")
            }
            .accessibilityIdentifier("topology.backend")
            if !network.isDocker {
                Picker(l("Modus", "Mode"), selection: Binding(get: { network.mode }, set: { update(.init(mode: $0)) })) {
                    Text(l("Geteilt", "Shared")).tag("shared")
                    if network.mode == "host" {
                        Text(l("Host (nicht unterstützt)", "Host (not supported)")).tag("host")
                    }
                }
                Toggle(l("Internet über NAT", "Internet via NAT"), isOn: Binding(get: { network.natEgress }, set: { update(.init(natEgress: $0)) }))
                    .accessibilityIdentifier("topology.nat")
                Toggle("DHCP", isOn: Binding(get: { network.dhcp }, set: { update(.init(dhcp: $0)) }))
            } else {
                Text(l("Docker-Netze haben kein NAT und kein DHCP. Genau eine VM mit docker und router besitzt die .2.",
                       "Docker networks have no NAT and no DHCP. Exactly one VM with docker and router owns .2."))
                    .font(.caption).foregroundStyle(palette.muted)
            }
        }
        Section("VMs") {
            ForEach(document.vms(on: network.name)) { vm in
                ElementLink(model: model, element: .vm(vm.name), detail: vm.ip(on: network.name) ?? "")
            }
            Button(l("VM hier anlegen", "Create VM here"), systemImage: "plus") { model.createVM(in: network.name) }
        }
        let policies = document.policies(of: network.name)
        Section(l("Zugriff", "Access")) {
            ForEach(policies) { policy in
                ElementLink(model: model, element: .policy(policy.name),
                            detail: policy.allow.count == 1 ? l("1 Regel", "1 rule") : l("\(policy.allow.count) Regeln", "\(policy.allow.count) rules"))
            }
            if policies.isEmpty {
                Button(l("Policy anlegen (deny-all)", "Create policy (deny-all)"), systemImage: "plus") {
                    model.change { try $0.ensurePolicy(for: network.name) }
                }
            }
            Button(l("In der Zugriffsmatrix zeigen", "Show in access matrix"), systemImage: "checkerboard.shield") { model.view = .access }
        }
        DeleteSection(model: model, element: element)
    }
}

private struct VMDetails: View {
    let model: TopologyEditorModel
    let document: TopologyDocument
    let vm: TopologyDocument.VM
    let openVM: (String) -> Void
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    private var element: TopologyElement { .vm(vm.name) }

    private func update(_ changes: TopologyDocument.VMChanges) { model.change { try $0.updateVM(vm.name, changes) } }

    private func sized(_ key: String, _ label: String, _ stored: String, _ changes: @escaping (String) -> TopologyDocument.VMChanges) -> some View {
        let name = vm.name
        return TopologyTextField(model: model, field: .init(element: element, key: key), label: label, stored: stored, prompt: l("Standard", "Default")) { text in
            let text = text.trimmingCharacters(in: .whitespaces)
            guard text.range(of: key == "memory" ? "^[1-9][0-9]*([KMGTPkmgtp][Ii]?[Bb]?)?$" : "^[1-9][0-9]*[KMGTPkmgtp][Ii]?[Bb]?$",
                             options: .regularExpression) != nil else {
                throw NativeMessage("Größe wie 2048MiB oder 20G angeben.", "Enter a size such as 2048MiB or 20G.")
            }
            try model.edit { try $0.updateVM(name, changes(text)) }
        }
    }

    var body: some View {
        Section {
            NameField(model: model, element: element)
            LabeledContent("Image", value: vm.from)
            TopologyTextField(model: model, field: .init(element: element, key: "cpus"), label: "vCPUs", stored: vm.cpus.map(String.init) ?? "",
                              prompt: l("Standard", "Default")) { [name = vm.name] text in
                guard let cpus = Int(text.trimmingCharacters(in: .whitespaces)), (1...256).contains(cpus) else {
                    throw NativeMessage("vCPUs: ganze Zahl ab 1", "vCPUs: whole number from 1")
                }
                try model.edit { try $0.updateVM(name, .init(cpus: cpus)) }
            }
            .accessibilityIdentifier("topology.cpus")
            sized("memory", l("Arbeitsspeicher", "Memory"), vm.memory ?? "") { .init(memory: $0) }
                .accessibilityIdentifier("topology.memory")
            sized("disk", "Disk", vm.disk) { .init(disk: $0) }
                .accessibilityIdentifier("topology.disk")
            Toggle(l("Grafische Konsole", "Graphical display"), isOn: Binding(
                get: { vm.graphics }, set: { update(.init(graphics: $0)) }
            ))
            .help(l("Wird beim nächsten Start der VM wirksam.", "Takes effect on next VM boot."))
            .accessibilityIdentifier("topology.graphics")
        }
        Section(l("Rollen", "Roles")) {
            role("router", l("Router – verbindet Netze", "Router – connects networks"))
            role("docker", "Docker")
        }
        if vm.isDocker || vm.hasWorkloads { TopologyDockerSection(model: model, vm: vm) }
        Section(l("Netzwerkkarten", "Interfaces")) {
            ForEach(Array(vm.nics.enumerated()), id: \.element.network) { index, nic in interface(index, nic) }
            TopologyAttachMenu(model: model, document: document, vm: vm)
        }
        dependencies
        let entrances = document.entrances.filter { $0.vm == vm.name }
        if !entrances.isEmpty {
            Section(l("Zugänge von außen", "Inbound access")) {
                ForEach(entrances) { Text("\($0.label) → :\($0.port)").lineLimit(1).truncationMode(.middle).help($0.label) }
            }
        }
        Section {
            Button(l("VM öffnen", "Open VM"), systemImage: "arrow.up.forward.square") { openVM(vm.name) }
        }
        DeleteSection(model: model, element: element)
    }

    private func role(_ role: String, _ title: String) -> some View {
        Toggle(title, isOn: Binding(get: { vm.roles.contains(role) }, set: { on in
            update(.init(roles: on ? vm.roles + [role] : vm.roles.filter { $0 != role }))
        }))
        .accessibilityIdentifier("topology.role." + role)
    }

    @ViewBuilder private func interface(_ index: Int, _ nic: TopologyDocument.NIC) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(TopologyStyle.color(of: nic.network, in: document)).frame(width: 8, height: 8)
            TopologyTextField(model: model, field: .init(element: element, key: "ip:" + nic.network), label: nic.network, stored: nic.ip, monospaced: true) { [name = vm.name] text in
                let ip = text.trimmingCharacters(in: .whitespaces)
                guard !ip.isEmpty else { throw NativeMessage("IP-Adresse angeben.", "Enter an IP address.") }
                try model.edit { try $0.updateIP(name, on: nic.network, ip: ip) }
            }
            .accessibilityIdentifier("topology.ip." + nic.network)
            Menu {
                Button(l("Als erstes Netz verwenden", "Use as first network")) { model.change { try $0.assignPrimary(vm.name, to: nic.network) } }
                    .disabled(index == 0)
                Menu(l("Wechseln zu", "Change to")) {
                    ForEach(document.networks.filter { vm.ip(on: $0.name) == nil }) { network in
                        Button(network.name) { model.change { try $0.reassign(vm.name, from: nic.network, to: network.name) } }
                    }
                }
                Button(l("Netz anzeigen", "Show network")) { model.reveal(.network(nic.network)) }
                Divider()
                Button(l("Trennen …", "Detach…"), role: .destructive) { model.requestDetach(vm.name, from: nic.network) }
                    .disabled(vm.nics.count < 2)
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(l("Aktionen für \(nic.network)", "Actions for \(nic.network)"))
            .accessibilityIdentifier("topology.interface." + nic.network)
        }
    }

    private var dependencies: some View {
        Section(l("Startet nach", "Starts after")) {
            ForEach(vm.dependsOn, id: \.self) { name in
                HStack {
                    Text(name)
                    Spacer()
                    Button(l("Entfernen", "Remove"), systemImage: "minus.circle") { update(.init(dependsOn: vm.dependsOn.filter { $0 != name })) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .help(l("Abhängigkeit entfernen", "Remove dependency"))
                }
            }
            let free = document.vms.map(\.name).filter { $0 != vm.name && !vm.dependsOn.contains($0) }
            Menu(l("Abhängigkeit hinzufügen", "Add dependency")) {
                ForEach(free, id: \.self) { name in Button(name) { update(.init(dependsOn: vm.dependsOn + [name])) } }
            }
            .disabled(free.isEmpty)
        }
    }
}

private struct RouteDetails: View {
    let model: TopologyEditorModel
    let document: TopologyDocument
    let route: TopologyDocument.Route
    @Environment(\.language) private var l

    private func binding(_ key: WritableKeyPath<TopologyDocument.Route, String>) -> Binding<String> {
        Binding(get: { route[keyPath: key] }, set: { value in
            var next = route
            next[keyPath: key] = value
            model.change { try $0.setRoute(next) }
        })
    }

    var body: some View {
        Section {
            NameField(model: model, element: .route(route.name))
            TopologyNamePicker(title: l("Von", "From"), options: document.networks.map(\.name), selection: binding(\.from))
            TopologyNamePicker(title: l("Nach", "To"), options: document.networks.map(\.name), selection: binding(\.to))
            TopologyNamePicker(title: "Via", options: document.vms.filter(\.isRouter).map(\.name), selection: binding(\.via))
        }
        Section {
            Button(l("Zugriff \(route.from) → \(route.to) zeigen", "Show access \(route.from) → \(route.to)"), systemImage: "checkerboard.shield") {
                model.view = .access
                model.pair = .init(source: route.from, target: route.to)
            }
        }
        DeleteSection(model: model, element: .route(route.name))
    }
}

private struct PolicyDetails: View {
    let model: TopologyEditorModel
    let document: TopologyDocument
    let policy: TopologyDocument.Policy
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        Section {
            NameField(model: model, element: .policy(policy.name))
            ElementLink(model: model, element: .network(policy.network), detail: l("Quelle", "Source"))
            TopologyViaPicker(model: model, document: document, policy: policy)
        } footer: {
            Text(l("deny-all: Nur die folgenden Regeln erlauben Verbindungen aus \(policy.network).",
                   "deny-all: Only the following rules allow connections from \(policy.network)."))
        }
        ForEach(Array(policy.allow.enumerated()), id: \.offset) { index, rule in
            Section {
                TopologyRuleFields(model: model, policy: policy.name, index: index, rule: rule, targets: document.networks.map(\.name) + ["internet"])
            } header: { Text(l("Regel \(index + 1)", "Rule \(index + 1)")) }
        }
        Section {
            Menu(l("Regel hinzufügen", "Add rule")) {
                ForEach(document.networks.map(\.name) + ["internet"], id: \.self) { target in
                    Button("→ " + (target == "internet" ? "Internet" : target)) {
                        model.change { try $0.setAllow(policy.name, policy.allow + [.init(to: target, proto: "tcp", ports: [443])]) }
                    }
                }
            }
            .accessibilityIdentifier("topology.rule.add")
        }
        DeleteSection(model: model, element: .policy(policy.name))
    }
}

struct TopologyViaPicker: View {
    let model: TopologyEditorModel
    let document: TopologyDocument
    let policy: TopologyDocument.Policy
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        let free = document.routers(for: { var copy = policy; copy.via = nil; return copy }()).map(\.name)
        let required = policy.via == nil && free.count > 1
        Picker("Via", selection: Binding(get: { policy.via ?? "" }, set: { model.setVia(policy.name, $0.isEmpty ? nil : $0) })) {
            Text(required ? l("Bitte wählen", "Please choose")
                 : free.count == 1 ? l("Automatisch (\(free[0]))", "Automatic (\(free[0]))") : l("Automatisch", "Automatic")).tag("")
            if let via = policy.via, !free.contains(via) { Text(via).tag(via) }
            ForEach(free, id: \.self) { Text($0).tag($0) }
        }
        .accessibilityIdentifier("topology.via." + policy.name)
        if required {
            Label(l("Mehrere Router passen – via ist Pflicht.", "Several routers match – via is required."), systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(palette.warning)
        }
    }
}

struct TopologyRuleFields: View {
    let model: TopologyEditorModel
    let policy: String
    let index: Int
    let rule: TopologyDocument.AllowRule
    var targets: [String]?
    @Environment(\.language) private var l

    var body: some View {
        if let targets {
            TopologyNamePicker(title: l("Ziel", "Target"), options: targets,
                               selection: Binding(get: { rule.to }, set: { value in model.updateRule(policy, index) { $0.to = value } }))
        }
        Picker(l("Protokoll", "Protocol"), selection: Binding(get: { rule.proto }, set: { value in
            model.updateRule(policy, index) { $0.proto = value; if value == "icmp" { $0.ports = [] } }
        })) {
            ForEach(["tcp", "udp", "icmp"], id: \.self) { Text($0.uppercased()).tag($0) }
        }
        .accessibilityIdentifier("topology.rule.\(policy).\(index).proto")
        if rule.proto != "icmp" || !rule.ports.isEmpty {
            TopologyTextField(model: model, field: .init(element: .policy(policy), key: "ports:\(index)"), label: "Ports",
                              stored: rule.ports.map(String.init).joined(separator: ", "), prompt: "80, 443") { text in
                let parts = text.split { $0 == "," || $0 == " " }.map(String.init)
                let ports = parts.compactMap(Int.init)
                guard ports.count == parts.count, ports.allSatisfy((1...65535).contains) else {
                    throw NativeMessage("Ports: Zahlen von 1 bis 65535, durch Komma getrennt", "Ports: numbers from 1 to 65535, separated by commas")
                }
                try model.edit { document in
                    guard var rules = document.policy(policy)?.allow, rules.indices.contains(index) else { return }
                    rules[index].ports = ports
                    try document.setAllow(policy, rules)
                }
            }
            .accessibilityIdentifier("topology.rule.\(policy).\(index).ports")
        }
        Button(l("Regel löschen …", "Delete rule…"), systemImage: "trash", role: .destructive) { model.requestDeletion(rule: index, of: policy) }
            .destructiveAction()
            .accessibilityIdentifier("topology.rule.\(policy).\(index).delete")
    }
}

/// Explains and edits one cell of the access matrix.
struct TopologyAccessEditor: View {
    let model: TopologyEditorModel
    let document: TopologyDocument
    let pair: TopologyEditorModel.Pair
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        let access = document.access(from: pair.source, to: pair.target)
        Section {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(TopologyAccessStyle.title(access, l)).fontWeight(.semibold)
                    Text(access.reason.text(l)).font(.callout).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: TopologyAccessStyle.symbol(access.state)).foregroundStyle(TopologyAccessStyle.color(access.state, palette))
            }
        }
        ForEach(Array(access.rules.enumerated()), id: \.offset) { number, entry in
            Section {
                TopologyRuleFields(model: model, policy: entry.policy, index: entry.index, rule: entry.rule)
            } header: { Text(l("Regel \(number + 1) · \(entry.policy)", "Rule \(number + 1) · \(entry.policy)")) }
        }
        Section {
            Button(l("Verbindung erlauben", "Allow connection"), systemImage: "plus") { model.allow(from: pair.source, to: pair.target) }
                .disabled(access.state == .direct || !model.canEdit)
                .accessibilityIdentifier("topology.rule.add")
        }
        let policies = document.policies.filter { policy in access.rules.contains { $0.policy == policy.name } }
        if !policies.isEmpty {
            Section("Router") {
                ForEach(policies) { policy in
                    TopologyViaPicker(model: model, document: document, policy: policy)
                    Button(policy.name) { model.reveal(.policy(policy.name)) }.buttonStyle(.link)
                }
            }
        }
        if pair.target != "internet", pair.source != pair.target { routes }
    }

    private var routes: some View {
        Section {
            let routes = document.routes.filter { $0.from == pair.source && $0.to == pair.target }
            ForEach(routes) { route in
                TopologyNamePicker(title: route.name, options: document.vms.filter(\.isRouter).map(\.name), selection: Binding(
                    get: { route.via },
                    set: { via in model.change { try $0.setRoute(.init(name: route.name, from: route.from, to: route.to, via: via)) } }))
                Button(l("Route löschen …", "Delete route…"), systemImage: "trash", role: .destructive) { model.requestDeletion([.route(route.name)]) }
                    .destructiveAction()
            }
            if routes.isEmpty {
                Button(l("Route anlegen", "Create route"), systemImage: "plus") { model.createRoute(from: pair.source, to: pair.target) }
                    .accessibilityIdentifier("topology.route.add")
            }
        } header: { Text(l("Route", "Route")) } footer: {
            Text(l("Regeln steuern den Zugriff. Die Route legt fest, welche VM den Weg übernimmt.",
                   "Rules control access. The route declares which VM takes the path."))
        }
    }
}
