import NativeToolsKit
import Observation
import SupervisorKit
import SwiftUI

// Each project gets its own view identity, selection, confirmation and reads.
struct NetworkResourcesView: View {
    let project: SupervisorProject?
    let client: SupervisorClient
    var navigate: ((WorkspacePage) -> Void)?
    var openTopology: ((SupervisorProject) -> Void)?
    var body: some View {
        NetworkPage(project: project, client: client, navigate: navigate, openTopology: openTopology).id(project)
    }
}

struct ContainerResourcesView: View {
    @Environment(\.language) private var l
    let project: SupervisorProject?
    let client: SupervisorClient
    let terminals: TerminalDock
    var navigate: ((WorkspacePage) -> Void)?
    var body: some View {
        if let project {
            ContainerPage(project: project, client: client, terminals: terminals, navigate: navigate).id(project)
        } else {
            ContentUnavailableView(l("Projekt auswählen", "Select a project"), systemImage: "shippingbox")
        }
    }
}

@MainActor @Observable
private final class ResourceFeed<Value: Sendable> {
    var value: Value?
    var readError: NativeMessage?
    var actionError: NativeMessage?
    var busy = false
    private var revision = 0

    func poll(_ read: () async throws -> Value) async {
        while !Task.isCancelled {
            if !busy { await reload(read) }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    func reload(_ read: () async throws -> Value) async {
        revision += 1
        let current = revision
        do {
            let latest = try await read()
            guard !Task.isCancelled, revision == current else { return }
            value = latest
            readError = nil
        } catch {
            if !Task.isCancelled, revision == current { readError = NativeMessage(error) }
        }
    }

    func perform(_ action: () async throws -> Void, then read: () async throws -> Value) async {
        guard !busy else { return }
        busy = true
        revision += 1
        actionError = nil
        do { try await action() } catch { actionError = NativeMessage(error) }
        await reload(read)
        busy = false
    }
}

private struct ResourceMessage: View {
    @Environment(\.language) private var l
    let error: NativeMessage?
    var body: some View {
        if let error {
            Label(error.text(l), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).textSelection(.enabled).padding(.horizontal)
        }
    }
}

private struct NetworkPage: View {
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
            PageHeader(title: project == nil ? l("Alle Netze", "All Networks") : l("Netze", "Networks"), symbol: "network",
                       detail: l("Neue Netze entstehen in der Topologie eines Projekts.", "New networks are added in a project's topology.")) {
                if project != nil, let navigate {
                    Button(l("Topologie öffnen", "Open topology"), systemImage: "point.3.connected.trianglepath.dotted") { navigate(.topology) }
                }
            }
            if let value = feed.value {
                // The default network appears in the list with its own label.
                // Only a default outside the listed scope needs a line here.
                if let name = value.defaultName, !value.networks.contains(where: \.isDefault) {
                    LabeledContent(l("Default-Netz", "Default network")) {
                        Text([name, value.defaultCIDR].compactMap { $0 }.joined(separator: " · ")).monospaced()
                    }
                    .padding(.horizontal, 20).padding(.bottom, 8)
                }
                if value.networks.isEmpty {
                    ContentUnavailableView(l("Keine Netze", "No networks"), systemImage: "network",
                        description: Text(l("VMs ohne eigenes Netz nutzen das Default-Netz des Hosts.", "VMs without a network use the host's default network.")))
                        .frame(maxHeight: .infinity)
                } else {
                    List(value.networks) { row in
                        HStack(alignment: .center) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.id).font(.headline)
                                HStack(spacing: 0) {
                                    if let cidr = row.cidr { Text(cidr).monospaced(); if row.backend != nil || row.state != nil { Text(" · ") } }
                                    Text([row.backend, row.state].compactMap { $0 }.joined(separator: " · "))
                                }
                                .foregroundStyle(.secondary)
                                if let count = row.attachments, count > 0 {
                                    Text(l("Belegt · \(count) Anschlüsse", "In use · \(count) attachments") + (row.attachmentVMs.isEmpty ? "" : " · " + row.attachmentVMs.joined(separator: ", ")))
                                } else if row.isAmbiguous {
                                    Text(l("Zuordnung nicht eindeutig", "Ambiguous assignment")).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if row.isDefault {
                                Label(l("Standardnetz des Hosts", "Host default network"), systemImage: "star")
                                    .foregroundStyle(.secondary)
                                    .help(l("VMs ohne eigenes Netz nutzen dieses Netz. Es lässt sich nicht löschen.",
                                            "VMs without a network use this network. It cannot be deleted."))
                                    .accessibilityIdentifier("resources.net.default." + row.id)
                            } else if let owner = row.declaredIn {
                                Button(l("In Topologie öffnen", "Open in topology"), systemImage: "point.3.connected.trianglepath.dotted") {
                                    if let openTopology { openTopology(owner) } else { navigate?(.topology) }
                                }
                                .help(l("Deklariert in hypernetwork.config.yaml von \(owner.name). Ändern oder löschen in der Topologie.",
                                        "Declared in hypernetwork.config.yaml of \(owner.name). Change or delete it in the topology."))
                                .disabled(openTopology == nil && navigate == nil)
                                .accessibilityIdentifier("resources.net.topology." + row.id)
                            } else {
                                Button(l("Löschen …", "Delete…"), role: .destructive) { pending = row }
                                    .disabled(!row.canDelete || feed.busy || feed.readError != nil)
                                    .destructiveAction()
                                    .accessibilityIdentifier("resources.net.delete." + row.id)
                            }
                        }
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("resources.net." + row.id)
                        .contextMenu {
                            Button(l("Name kopieren", "Copy name")) { ProjectFolder.copy(row.id) }
                            if let cidr = row.cidr { Button(l("CIDR kopieren", "Copy CIDR")) { ProjectFolder.copy(cidr) } }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            } else if feed.readError == nil { ProgressView(l("Netze laden …", "Loading networks…")).padding() }
            ResourceMessage(error: feed.actionError ?? feed.readError)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("resources.networks")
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
}

private struct ContainerPage: View {
    @Environment(\.language) private var l
    let project: SupervisorProject
    let client: SupervisorClient
    let terminals: TerminalDock
    let navigate: ((WorkspacePage) -> Void)?
    @State private var feed = ResourceFeed<ContainerResources>()
    @State private var selectedID: String?
    @State private var inspect = ""
    @State private var inspectError: NativeMessage?
    @State private var inspectRevision = 0
    @State private var showRun = false
    private struct PendingAction: Identifiable {
        let action: ContainerAction
        let container: ProjectContainer
        var id: String { container.id }
    }
    @State private var pending: PendingAction?
    private func read() async throws -> ContainerResources { try await client.containerResources(project: project) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: l("Container", "Containers"), symbol: "shippingbox", detail: containerSummary) {
                if selectedID == nil, case .running = feed.value?.host {
                    Button(l("Container erstellen", "Create container"), systemImage: "plus") { showRun = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(feed.busy || feed.readError != nil)
                        .accessibilityIdentifier("resources.container.run")
                }
            }
            if let value = feed.value {
                switch value.host {
                case .missing:
                    ContentUnavailableView {
                        Label(l("Keine Docker-VM", "No Docker VM"), systemImage: "shippingbox")
                    } description: {
                        Text(l("Gib einer VM die Rolle „docker“. Danach laufen hier ihre Container.",
                               "Give a VM the “docker” role. Its containers then appear here."))
                    } actions: {
                        if let navigate { Button(l("Topologie öffnen", "Open topology")) { navigate(.topology) } }
                    }.frame(maxHeight: .infinity)
                case .inactive(let state):
                    if state == "stopped" {
                        ContentUnavailableView {
                            Label(l("Docker-VM ist gestoppt", "Docker VM is stopped"), systemImage: "pause.circle")
                        } actions: {
                            if let navigate { Button(l("Zum Betrieb", "Go to operations")) { navigate(.project(project.id)) } }
                        }.frame(maxHeight: .infinity)
                    } else {
                        ContentUnavailableView(l("Docker-VM: \(state)", "Docker VM: \(state)"), systemImage: "desktopcomputer")
                    }
                case .running(let vmID): inventory(value, vmID: vmID)
                }
            } else if feed.readError == nil { ProgressView(l("Container laden …", "Loading containers…")).padding() }
            ResourceMessage(error: feed.actionError ?? feed.readError)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await feed.poll(read) }
        .sheet(isPresented: $showRun) {
            ContainerRunForm { input in
                guard let value = feed.value, case .running = value.host else { return }
                showRun = false
                Task {
                    await feed.perform({ selectedID = try await client.runContainer(input, projectName: value.projectName) }, then: read)
                }
            }
        }
        .sheet(item: $pending) { operation in
            ConfirmationSheet(id: "resources.container.confirm",
                              title: operation.action == .restart ? l("Container neu starten?", "Restart container?") : l("Container stoppen?", "Stop container?"),
                              message: operation.container.names ?? operation.container.id,
                              action: operation.action == .restart ? l("Neu starten", "Restart") : l("Stoppen", "Stop")) {
                run(operation.action, on: operation.container)
            }
        }
    }

    @ViewBuilder private func inventory(_ value: ContainerResources, vmID: String) -> some View {
        if let id = selectedID {
            Button(l("Zur Containerliste", "Back to containers"), systemImage: "chevron.left") { selectedID = nil }
                .buttonStyle(.borderless).accessibilityIdentifier("resources.container.back").padding(.horizontal, 20)
            if let row = value.container(matching: id) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(row.names ?? row.id).font(.title2)
                    HStack {
                        actions(row)
                        if let id = DockerContainerID(row.id) {
                            let target = ContainerTerminalTarget(projectID: project.id, vmID: vmID, id: id)
                            Button(l("Container-Shell öffnen", "Open container shell")) { terminals.openContainer(target) }
                                .disabled(!row.running || feed.busy || feed.readError != nil)
                                .accessibilityIdentifier("resources.container.shell")
                                .preference(key: ContainerTerminalPreference.self,
                                            value: terminals.selected(.container(target)).map {
                                                .init(projectID: project.id, tabID: $0)
                                            })
                        }
                    }
                    if let inspectError { ResourceMessage(error: inspectError) }
                    else if inspect.isEmpty { ProgressView(l("Details laden …", "Loading details…")) }
                    else {
                        ScrollView {
                            Text(inspect).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                                .accessibilityIdentifier("resources.container.inspect")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 8)
                .task(id: "\(row.id)/\(inspectRevision)") {
                    inspect = ""
                    inspectError = nil
                    do {
                        let text = try await client.inspectContainer(projectName: value.projectName, id: row.id)
                        if !Task.isCancelled { inspect = text }
                    } catch { if !Task.isCancelled { inspectError = NativeMessage(error) } }
                }
            } else { ContentUnavailableView(l("Container fehlt", "Container missing"), systemImage: "shippingbox") }
        } else {
            if value.containers.isEmpty {
                ContentUnavailableView(l("Keine Container", "No containers"), systemImage: "shippingbox").frame(maxHeight: .infinity)
            } else {
                List(value.containers) { row in
                    HStack {
                        Button { selectedID = row.id } label: {
                            VStack(alignment: .leading) {
                                Label(row.names ?? row.id, systemImage: row.running ? "circle.fill" : "circle").font(.headline)
                                Text([row.image, row.status ?? row.state, row.ip, row.ports].compactMap { $0 }
                                    .filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("resources.container." + row.id)
                        Spacer()
                        actions(row)
                    }
                }
            }
        }
    }

    @ViewBuilder private func actions(_ row: ProjectContainer) -> some View {
        HStack {
            if row.running {
                Button(l("Stoppen …", "Stop…")) { confirm(.stop, row) }.accessibilityIdentifier("resources.container.stop." + row.id)
                Button(l("Neu starten …", "Restart…")) { confirm(.restart, row) }.accessibilityIdentifier("resources.container.restart." + row.id)
            } else {
                Button(l("Starten", "Start")) { run(.start, on: row) }.accessibilityIdentifier("resources.container.start." + row.id)
            }
        }.disabled(feed.busy || feed.readError != nil)
    }

    private var containerSummary: String? {
        guard let value = feed.value, case .running(let vm) = value.host else { return nil }
        let running = value.containers.count(where: \.running)
        return vm + " · " + l("\(running) von \(value.containers.count) laufen", "\(running) of \(value.containers.count) running")
    }

    private func confirm(_ action: ContainerAction, _ container: ProjectContainer) {
        pending = PendingAction(action: action, container: container)
    }
    private func run(_ action: ContainerAction, on row: ProjectContainer) {
        guard let value = feed.value, case .running = value.host else { return }
        Task {
            await feed.perform({ try await client.updateContainer(action, projectName: value.projectName, id: row.id) }, then: read)
            inspectRevision += 1
        }
    }
}

private struct ContainerRunForm: View {
    @Environment(\.language) private var l
    @Environment(\.dismiss) private var dismiss
    @State private var image = ""
    @State private var name = ""
    @State private var env = ""
    @State private var ports = ""
    @State private var cmd = ""
    let submit: (ContainerRunRequest) -> Void

    var body: some View {
        Form {
            TextField("Image", text: $image, prompt: Text("alpine:latest"))
                .accessibilityIdentifier("resources.run.image")
            TextField("Name", text: $name)
                .accessibilityIdentifier("resources.run.name")
            TextField(l("Umgebung (KEY=VALUE je Zeile)", "Environment (KEY=VALUE per line)"), text: $env, axis: .vertical)
                .accessibilityIdentifier("resources.run.env")
            TextField(l("Ports (Host:Gast je Zeile)", "Ports (host:guest per line)"), text: $ports, axis: .vertical)
                .accessibilityIdentifier("resources.run.ports")
            TextField(l("Befehl und Argumente (je eine Zeile)", "Command and arguments (one per line)"), text: $cmd, axis: .vertical)
            HStack {
                Spacer()
                Button(l("Abbrechen", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(l("Erstellen", "Create")) {
                    submit(ContainerRunRequest(image: image.trimmingCharacters(in: .whitespacesAndNewlines),
                                               name: name.isEmpty ? nil : name, env: lines(env),
                                               ports: lines(ports), cmd: lines(cmd)))
                }.keyboardShortcut(.defaultAction).disabled(image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("resources.run.submit")
            }
        }
        .formStyle(.grouped).padding().frame(width: 520)
    }
    private func lines(_ value: String) -> [String] {
        value.split(whereSeparator: \.isNewline).map(String.init)
    }
}
