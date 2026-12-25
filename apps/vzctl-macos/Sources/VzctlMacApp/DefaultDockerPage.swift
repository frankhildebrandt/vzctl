import SupervisorKit
import SwiftUI

/// Host page of the default Docker VM `default/docker`: state and
/// housekeeping, start/stop/clean-up, and its containers. Reading never
/// starts the VM; creating a container does (ensure first).
struct DefaultDockerPage: View {
    @Environment(\.language) private var l
    let client: SupervisorClient
    let terminals: TerminalDock
    /// A new value reads again and keeps the open container and running job.
    var refreshID = 0
    let navigate: (WorkspacePage) -> Void
    struct Snapshot: Sendable {
        let status: DefaultDockerStatus
        /// Read only while the VM runs.
        let containers: ContainerResources?
    }
    @State private var feed = ResourceFeed<Snapshot>()
    @State private var selectedID: String?
    @State private var showRun = false
    @State private var confirming: Confirmation?
    @State private var job: DefaultDockerAction?
    private var locked: Bool { feed.busy || feed.readError != nil }

    private enum Confirmation: String, Identifiable {
        case stop, cleanUp
        var id: String { rawValue }
    }

    private func read() async throws -> Snapshot {
        let status = try await client.defaultDockerStatus()
        return Snapshot(status: status, containers: status.isRunning ? try await client.defaultDockerContainers() : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeader(title: "Default-Docker", symbol: WorkspaceSymbol.container, detail: summary)
            if let value = feed.value {
                DefaultDockerStatusPanel(status: value.status).padding(.horizontal, 20)
                if let job { ProgressView(progressLabel(job)).controlSize(.small).padding(.horizontal, 20) }
                content(value)
            } else if feed.readError == nil { ProgressView(l("Status laden …", "Loading status…")).padding() }
            ResourceMessage(error: feed.actionError ?? feed.readError)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .toolbar { pageActions }
        .task(id: refreshID) {
            let events = client.subscribeEvents {
                $0.type == .defaultDockerStatus || $0.data.vm_id == DefaultDocker.project + "/" + DefaultDocker.vm
            }
            await feed.poll(read) { await events.waitForRefresh(upTo: .seconds(5)) }
            events.cancel()
        }
        .sheet(isPresented: $showRun) {
            ContainerRunForm { input in
                showRun = false
                create(input)
            }
        }
        .sheet(item: $confirming) { confirmation in
            switch confirmation {
            case .stop:
                ConfirmationSheet(id: "default-docker.confirm.stop", title: l("Default-Docker-VM stoppen?", "Stop the default Docker VM?"),
                                  message: l("Laufende Container werden beendet. Die VM startet beim nächsten Docker-Aufruf wieder.",
                                             "Running containers end. The VM starts again on the next Docker call."),
                                  action: l("Stoppen", "Stop")) { run(.stop) }
            case .cleanUp:
                ConfirmationSheet(id: "default-docker.confirm.clean-up", title: l("Jetzt aufräumen?", "Clean up now?"),
                                  message: l("Entfernt gestoppte Container, ungenutzte Images und alten Build-Cache und gibt Platz an den Mac zurück. Volumes bleiben. Ist die VM im Leerlauf, wird sie danach gestoppt.",
                                             "Removes stopped containers, dangling images and old build cache and returns space to the Mac. Volumes stay. An idle VM is stopped afterwards."),
                                  action: l("Aufräumen", "Clean up")) { run(.cleanUp) }
            }
        }
    }

    @ViewBuilder private func content(_ value: Snapshot) -> some View {
        let status = value.status
        if !status.enabled {
            ContentUnavailableView {
                Label(l("Default-Docker-VM ist deaktiviert", "Default Docker VM is disabled"), systemImage: "pause.circle")
            } actions: {
                Button(l("Einstellungen öffnen", "Open settings")) { navigate(.settings) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let containers = value.containers, case .running(let vmID) = containers.host {
            ContainerInventory(resources: containers, vmID: vmID, scopeID: DefaultDocker.project, client: client,
                               terminals: terminals, locked: locked, selectedID: $selectedID) { action in
                await feed.perform(action, then: read)
            }
        } else if status.state == "missing" || status.state == "stopped" {
            ContentUnavailableView {
                Label(status.exists ? l("Default-Docker-VM ist gestoppt", "Default Docker VM is stopped")
                                    : l("Default-Docker-VM ist noch nicht angelegt", "Default Docker VM is not created yet"),
                      systemImage: status.exists ? "pause.circle" : WorkspaceSymbol.container)
            } description: {
                Text(l("Sie startet bei Bedarf, z. B. mit dem ersten Container.",
                       "It starts on demand, e.g. with the first container."))
            } actions: {
                Button(status.exists ? l("Starten", "Start") : l("Anlegen und starten", "Create and start")) { run(.ensure) }
                    .disabled(locked)
                    .accessibilityIdentifier("default-docker.start")
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(l("Default-Docker-VM: \(status.state)", "Default Docker VM: \(status.state)"),
                                   systemImage: WorkspaceSymbol.vm)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Lifecycle of the VM; an open container of a running VM brings its own actions.
    @ToolbarContentBuilder private var pageActions: some ToolbarContent {
        if let status = feed.value?.status, status.enabled, selectedID == nil || !status.isRunning {
            ToolbarSpacer(.fixed)
            ToolbarItemGroup {
                Group {
                    if status.isRunning {
                        Button(l("Jetzt aufräumen …", "Clean up now…"), systemImage: "wand.and.sparkles") { confirming = .cleanUp }
                            .help(l("Jetzt aufräumen …", "Clean up now…"))
                            .accessibilityIdentifier("default-docker.clean-up")
                        Button(l("Stoppen …", "Stop…"), systemImage: "stop.fill") { confirming = .stop }
                            .help(l("Stoppen …", "Stop…"))
                            .accessibilityIdentifier("default-docker.stop")
                    } else {
                        Button(l("Starten", "Start"), systemImage: "play.fill") { run(.ensure) }
                            .help(l("Starten", "Start"))
                }
                Button(l("Container erstellen", "Create container"), systemImage: "plus") { showRun = true }
                    .help(l("Container erstellen", "Create container"))
                    .accessibilityIdentifier("default-docker.container.run")
                }
                .disabled(locked)
            }
        }
    }

    private var summary: String? {
        guard let containers = feed.value?.containers, case .running(let vm) = containers.host else { return nil }
        return containers.summary(vm: vm, l)
    }

    private func progressLabel(_ action: DefaultDockerAction) -> String {
        switch action {
        case .ensure: l("Default-Docker-VM startet …", "Starting the default Docker VM…")
        case .stop: l("Default-Docker-VM stoppt …", "Stopping the default Docker VM…")
        case .cleanUp: l("Räume auf …", "Cleaning up…")
        }
    }

    private func run(_ action: DefaultDockerAction) {
        Task {
            job = action
            await feed.perform({ try await client.runDefaultDocker(action) }, then: read)
            job = nil
        }
    }

    /// A stopped or missing VM is brought up as a job first: creating it
    /// takes longer than one synchronous request may.
    private func create(_ input: ContainerRunRequest) {
        let running = feed.value?.status.isRunning == true
        Task {
            job = running ? nil : .ensure
            await feed.perform({
                if !running { try await client.runDefaultDocker(.ensure) }
                selectedID = try await client.runContainer(input, projectName: DefaultDocker.project)
            }, then: read)
            job = nil
        }
    }
}
