import SupervisorKit
import SwiftUI

/// Networks of the host or of one project in one panel. Declared networks
/// open in the topology; only undeclared host networks can be deleted here.
struct NetworkPage: View {
    @Environment(\.language) private var l
    let project: SupervisorProject?
    let client: SupervisorClient
    let navigate: ((WorkspacePage) -> Void)?
    let openTopology: ((SupervisorProject) -> Void)?
    @State private var feed = ResourceFeed<NetworkResources>()
    @State private var pending: NetworkResource?
    private func read() async throws -> NetworkResources { try await client.networkResources(project: project) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: project == nil ? l("Alle Netze", "All Networks") : l("Netze", "Networks"), symbol: WorkspaceSymbol.network,
                       detail: l("Neue Netze entstehen in der Topologie eines Projekts.", "New networks are added in a project's topology."))
            if let value = feed.value {
                if value.networks.isEmpty && value.defaultName == nil {
                    ContentUnavailableView(l("Keine Netze", "No networks"), systemImage: WorkspaceSymbol.network,
                        description: Text(l("VMs ohne eigenes Netz nutzen das Default-Netz des Hosts.", "VMs without a network use the host's default network.")))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        WorkspaceListPanel { rows(value) }
                            .padding(.horizontal, 20).padding(.bottom, 20)
                    }
                }
            } else if feed.readError == nil { ProgressView(l("Netze laden …", "Loading networks…")).padding() }
            ResourceMessage(error: feed.actionError ?? feed.readError)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("resources.networks")
        .toolbar { pageActions }
        .task { await feed.poll(read) }
        .sheet(item: $pending) { row in
            ConfirmationSheet(id: "resources.net.confirm", title: l("Netz löschen?", "Delete network?"),
                              message: l("\(row.id) wird vom Host entfernt. Es ist in keiner Projektdatei deklariert.",
                                         "\(row.id) is removed from the host. No project file declares it."),
                              action: l("Löschen", "Delete")) {
                Task { await feed.perform({ try await client.deleteNetwork(row) }, then: read) }
            }
        }
    }

    @ToolbarContentBuilder private var pageActions: some ToolbarContent {
        if project != nil, let navigate {
            ToolbarSpacer(.fixed)
            ToolbarItemGroup {
                Button(l("Topologie öffnen", "Open topology"), systemImage: WorkspaceSymbol.topology) { navigate(.topology) }
                    .help(l("Netze in der Topologie anlegen, ändern oder löschen", "Add, change or delete networks in the topology"))
                    .accessibilityIdentifier("resources.net.open-topology")
            }
        }
    }

    /// A default network outside the listed scope (the host default on a
    /// project page) gets a row of its own on top.
    @ViewBuilder private func rows(_ value: NetworkResources) -> some View {
        if let name = value.defaultName, !value.networks.contains(where: \.isDefault) {
            WorkspaceListRow(identifier: "resources.net." + name) {
                NetworkRowLabel(name: name, cidr: value.defaultCIDR, isDefault: true)
            } actions: {
                copyItems(name: name, cidr: value.defaultCIDR)
            }
        }
        ForEach(value.networks) { row in
            WorkspaceListRow(identifier: "resources.net." + row.id, open: topologyAction(row)) {
                NetworkRowLabel(name: row.id, cidr: row.cidr, facts: [row.backend, row.state == "active" ? nil : row.state].compactMap { $0 },
                                usage: usage(row), isDefault: row.isDefault)
                    .help(declaredHelp(row) ?? "")
            } actions: {
                menuItems(row)
            }
        }
    }

    @ViewBuilder private func menuItems(_ row: NetworkResource) -> some View {
        if let open = topologyAction(row) {
            Button(l("In Topologie öffnen", "Open in topology"), systemImage: WorkspaceSymbol.topology, action: open)
            Divider()
        }
        copyItems(name: row.id, cidr: row.cidr)
        if !row.isDefault && row.declaredIn == nil {
            Divider()
            Button(l("Löschen …", "Delete…"), systemImage: "trash", role: .destructive) { pending = row }
                .disabled(!row.canDelete || feed.busy || feed.readError != nil)
                .accessibilityIdentifier("resources.net.delete." + row.id)
        }
    }

    @ViewBuilder private func copyItems(name: String, cidr: String?) -> some View {
        Button(l("Name kopieren", "Copy name"), systemImage: "doc.on.doc") { ProjectFolder.copy(name) }
        if let cidr { Button(l("CIDR kopieren", "Copy CIDR"), systemImage: "doc.on.doc") { ProjectFolder.copy(cidr) } }
    }

    /// Declared networks open in the topology of the project that declares them.
    private func topologyAction(_ row: NetworkResource) -> (() -> Void)? {
        guard let owner = row.declaredIn else { return nil }
        if let openTopology { return { openTopology(owner) } }
        if let navigate { return { navigate(.topology) } }
        return nil
    }

    private func declaredHelp(_ row: NetworkResource) -> String? {
        row.declaredIn.map {
            l("Deklariert in hypernetwork.config.yaml von \($0.name). Ändern oder löschen in der Topologie.",
              "Declared in hypernetwork.config.yaml of \($0.name). Change or delete it in the topology.")
        }
    }

    private func usage(_ row: NetworkResource) -> String? {
        if let count = row.attachments, count > 0 {
            let vms = row.attachmentVMs.isEmpty ? "" : " · " + row.attachmentVMs.joined(separator: ", ")
            return l("Belegt · \(count) Anschlüsse", "In use · \(count) attachments") + vms
        }
        return row.isAmbiguous ? l("Zuordnung nicht eindeutig", "Ambiguous assignment") : nil
    }
}

/// Name, address facts and usage of one network; the default carries a badge.
private struct NetworkRowLabel: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let name: String
    let cidr: String?
    var facts: [String] = []
    var usage: String?
    let isDefault: Bool

    var body: some View {
        HStack(spacing: 10) {
            WorkspaceRowSymbol(symbol: WorkspaceSymbol.network)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name).font(.body.weight(.medium)).foregroundStyle(palette.ink)
                HStack(spacing: 0) {
                    if let cidr { Text(verbatim: cidr).monospaced() }
                    if cidr != nil && !facts.isEmpty { Text(verbatim: " · ") }
                    Text(verbatim: facts.joined(separator: " · "))
                }
                if let usage { Text(verbatim: usage) }
            }
            .font(.callout).foregroundStyle(palette.muted)
            Spacer(minLength: 8)
            if isDefault {
                WorkspaceStatusPill(title: l("Standard", "Default"), symbol: "star.fill", color: palette.accent)
                    .help(l("VMs ohne eigenes Netz nutzen dieses Netz. Es lässt sich nicht löschen.",
                            "VMs without a network use this network. It cannot be deleted."))
                    .accessibilityIdentifier("resources.net.default." + name)
            }
        }
    }
}
