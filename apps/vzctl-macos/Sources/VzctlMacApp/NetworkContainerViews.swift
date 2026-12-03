import NativeToolsKit
import Observation
import SupervisorKit
import SwiftUI

// Each project gets its own view identity, selection, confirmation and reads.
struct NetworkResourcesView: View {
    let project: SupervisorProject?
    let client: SupervisorClient
    var body: some View { NetworkPage(project: project, client: client).id(project) }
}

struct ContainerResourcesView: View {
    let project: SupervisorProject?
    let client: SupervisorClient
    let terminals: TerminalDock
    var body: some View {
        if let project {
            ContainerPage(project: project, client: client, terminals: terminals).id(project)
        } else {
            ContentUnavailableView("Projekt auswählen", systemImage: "shippingbox")
        }
    }
}

@MainActor @Observable
private final class ResourceFeed<Value: Sendable> {
    var value: Value?
    var readError: String?
    var actionError: String?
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
            if !Task.isCancelled, revision == current { readError = error.localizedDescription }
        }
    }

    func perform(_ action: () async throws -> Void, then read: () async throws -> Value) async {
        guard !busy else { return }
        busy = true
        revision += 1
        actionError = nil
        do { try await action() } catch { actionError = error.localizedDescription }
        await reload(read)
        busy = false
    }
}

private struct ResourceMessage: View {
    let error: String?
    var body: some View {
        if let error {
            Label(error, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).textSelection(.enabled).padding(.horizontal)
        }
    }
}

private struct NetworkPage: View {
    let project: SupervisorProject?
    let client: SupervisorClient
    @State private var feed = ResourceFeed<NetworkResources>()
    @State private var pending: NetworkResource?
    @State private var confirming = false
    private func read() async throws -> NetworkResources { try await client.networkResources(project: project) }

    var body: some View {
        VStack(alignment: .leading) {
            if let value = feed.value {
                if let name = value.defaultName {
                    LabeledContent("Default-Netz", value: [name, value.defaultCIDR].compactMap { $0 }.joined(separator: " · "))
                        .padding(.horizontal)
                }
                if value.networks.isEmpty {
                    ContentUnavailableView("Keine Netze", systemImage: "network")
                } else {
                    List(value.networks) { row in
                        HStack(alignment: .center) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.id).font(.headline)
                                Text([row.cidr, row.backend, row.state, row.isDefault ? "Default" : nil]
                                    .compactMap { $0 }.joined(separator: " · ")).foregroundStyle(.secondary)
                                if let count = row.attachments, count > 0 {
                                    Text("Belegt · \(count) Anschlüsse" + (row.attachmentVMs.isEmpty ? "" : " · " + row.attachmentVMs.joined(separator: ", ")))
                                } else if !row.canDelete {
                                    Text("Zuordnung nicht eindeutig").foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("Löschen", role: .destructive) {
                                pending = row
                                confirming = true
                            }
                            .disabled(!row.canDelete || feed.busy || feed.readError != nil)
                            .accessibilityIdentifier("resources.net.delete." + row.id)
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("resources.net." + row.id)
                    }
                }
            } else if feed.readError == nil { ProgressView("Netze laden …").padding() }
            ResourceMessage(error: feed.actionError ?? feed.readError)
        }
        .navigationTitle("Netze")
        .accessibilityIdentifier("resources.networks")
        .task { await feed.poll(read) }
        .alert("Netz löschen?", isPresented: $confirming, presenting: pending) { row in
            Button("Abbrechen", role: .cancel) { pending = nil }
            Button("Löschen", role: .destructive) {
                pending = nil
                Task {
                    await feed.perform({
                        try await client.deleteNetwork(row)
                    }, then: read)
                }
            }
        } message: { Text($0.id) }
    }
}

private struct ContainerPage: View {
    let project: SupervisorProject
    let client: SupervisorClient
    let terminals: TerminalDock
    @State private var feed = ResourceFeed<ContainerResources>()
    @State private var selectedID: String?
    @State private var inspect = ""
    @State private var inspectError: String?
    @State private var inspectRevision = 0
    @State private var showRun = false
    @State private var confirming = false
    @State private var pending: (action: ContainerAction, container: ProjectContainer)?
    private func read() async throws -> ContainerResources { try await client.containerResources(project: project) }

    var body: some View {
        VStack(alignment: .leading) {
            if let value = feed.value {
                switch value.host {
                case .missing: ContentUnavailableView("Keine Docker-VM", systemImage: "shippingbox")
                case .inactive(let state):
                    if state == "stopped" {
                        ContentUnavailableView("Docker-VM ist gestoppt", systemImage: "pause.circle")
                    } else {
                        ContentUnavailableView("Docker-VM: \(state)", systemImage: "desktopcomputer")
                    }
                case .running(let vmID): inventory(value, vmID: vmID)
                }
            } else if feed.readError == nil { ProgressView("Container laden …").padding() }
            ResourceMessage(error: feed.actionError ?? feed.readError)
        }
        .navigationTitle("Container")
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
        .alert(pending?.action == .restart ? "Container neu starten?" : "Container stoppen?",
               isPresented: $confirming, presenting: pending) { operation in
            Button("Abbrechen", role: .cancel) { pending = nil }
            Button(operation.action == .restart ? "Neu starten" : "Stoppen", role: .destructive) {
                pending = nil
                run(operation.action, on: operation.container)
            }
        } message: { Text($0.container.names ?? $0.container.id) }
    }

    @ViewBuilder private func inventory(_ value: ContainerResources, vmID: String) -> some View {
        if let id = selectedID {
            Button("Zur Containerliste", systemImage: "chevron.left") { selectedID = nil }
                .accessibilityIdentifier("resources.container.back").padding(.horizontal)
            if let row = value.container(matching: id) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(row.names ?? row.id).font(.title2)
                    HStack {
                        actions(row)
                        if let id = DockerContainerID(row.id) {
                            let target = ContainerTerminalTarget(projectID: project.id, vmID: vmID, id: id)
                            Button("Container-Shell öffnen") { terminals.openContainer(target) }
                                .disabled(!row.running || feed.busy || feed.readError != nil)
                                .accessibilityIdentifier("resources.container.shell")
                                .preference(key: ContainerTerminalPreference.self,
                                            value: terminals.selected(.container(target)).map {
                                                .init(projectID: project.id, tabID: $0)
                                            })
                        }
                    }
                    if let inspectError { ResourceMessage(error: inspectError) }
                    else if inspect.isEmpty { ProgressView("Details laden …") }
                    else {
                        ScrollView {
                            Text(inspect).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                                .accessibilityIdentifier("resources.container.inspect")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding()
                .task(id: "\(row.id)/\(inspectRevision)") {
                    inspect = ""
                    inspectError = nil
                    do {
                        let text = try await client.inspectContainer(projectName: value.projectName, id: row.id)
                        if !Task.isCancelled { inspect = text }
                    } catch { if !Task.isCancelled { inspectError = error.localizedDescription } }
                }
            } else { ContentUnavailableView("Container fehlt", systemImage: "shippingbox") }
        } else {
            Button("Container erstellen", systemImage: "plus") { showRun = true }
                .disabled(feed.busy || feed.readError != nil)
                .accessibilityIdentifier("resources.container.run").padding(.horizontal)
            if value.containers.isEmpty {
                ContentUnavailableView("Keine Container", systemImage: "shippingbox")
            } else {
                List(value.containers) { row in
                    HStack {
                        Button { selectedID = row.id } label: {
                            VStack(alignment: .leading) {
                                Text(row.names ?? row.id).font(.headline)
                                Text([row.image, row.status ?? row.state, row.ip, row.ports].compactMap { $0 }
                                    .filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(.secondary)
                            }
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
                Button("Stoppen") { confirm(.stop, row) }.accessibilityIdentifier("resources.container.stop." + row.id)
                Button("Neu starten") { confirm(.restart, row) }.accessibilityIdentifier("resources.container.restart." + row.id)
            } else {
                Button("Starten") { run(.start, on: row) }.accessibilityIdentifier("resources.container.start." + row.id)
            }
        }.disabled(feed.busy || feed.readError != nil)
    }

    private func confirm(_ action: ContainerAction, _ container: ProjectContainer) {
        pending = (action, container)
        confirming = true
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
            TextField("Name", text: $name)
            TextField("Umgebung (KEY=VALUE je Zeile)", text: $env, axis: .vertical)
            TextField("Ports (Host:Gast je Zeile)", text: $ports, axis: .vertical)
            TextField("Befehl und Argumente (je eine Zeile)", text: $cmd, axis: .vertical)
            HStack {
                Spacer()
                Button("Abbrechen") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Erstellen") {
                    submit(ContainerRunRequest(image: image.trimmingCharacters(in: .whitespacesAndNewlines),
                                               name: name.isEmpty ? nil : name, env: lines(env),
                                               ports: lines(ports), cmd: lines(cmd)))
                }.keyboardShortcut(.defaultAction).disabled(image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .formStyle(.grouped).padding().frame(width: 520)
    }
    private func lines(_ value: String) -> [String] {
        value.split(whereSeparator: \.isNewline).map(String.init)
    }
}
