import Foundation
import Observation

public enum ProjectWindowState: Equatable, Sendable {
    case idle, loading, ready
    case offline(String), failed(String)
}

@MainActor @Observable
public final class ProjectWindowModel {
    public private(set) var projects: [SupervisorProject] = []
    public private(set) var vms: [ProjectVM] = []
    public private(set) var selectedProject: SupervisorProject?
    public private(set) var selectedVMID: String?
    public private(set) var inspection: VMInspection?
    public private(set) var sources: [GuestLogSource] = []
    public private(set) var selectedSource: String?
    public private(set) var lines: [GuestLogLine] = []
    public private(set) var inventoryState: ProjectWindowState = .idle
    public private(set) var detailState: ProjectWindowState = .idle
    public private(set) var logState: ProjectWindowState = .idle

    public var reportFailure: ((DiagnosticOperation, DiagnosticIssue) -> Void)?

    private let api: any ProjectAPI
    private let pollInterval: Duration
    private let retryInterval: Duration
    @ObservationIgnored private var active = false
    @ObservationIgnored private var loadsVMs = true
    @ObservationIgnored private var inventoryTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var logTask: Task<Void, Never>?
    @ObservationIgnored private var streamID = UUID()
    @ObservationIgnored private var preferredSource: String?
    @ObservationIgnored private var autoSelectSource = true

    public convenience init(api: any ProjectAPI) {
        self.init(api: api, pollInterval: .seconds(5), retryInterval: .seconds(2))
    }

    init(api: any ProjectAPI, pollInterval: Duration, retryInterval: Duration) {
        self.api = api
        self.pollInterval = pollInterval
        self.retryInterval = retryInterval
    }

    public func start(loadVMs: Bool = true) {
        guard !active else { return }
        active = true
        loadsVMs = loadVMs
        refresh()
    }

    public func close() {
        active = false
        inventoryTask?.cancel()
        inventoryTask = nil
        clearVMSelection()
        inventoryState = .idle
    }

    public func refresh() {
        guard active else { return }
        loadInventory()
        if let id = selectedVMID {
            endStream()
            loadDetail(id)
        }
    }

    public func openProject(folder: URL, loadVMs: Bool = true,
                            onOpen: ((SupervisorProject) -> Void)? = nil,
                            onError: ((any Error) -> Void)? = nil) {
        guard active else { return }
        inventoryTask?.cancel()
        clearVMSelection()
        inventoryState = .loading
        inventoryTask = Task { [weak self, api] in
            do {
                // Registration may write to the supervisor. Only explicit user
                // actions invoke it, including after an ambiguous interruption.
                let project = try await api.openProject(folder: folder)
                try Task.checkCancellation()
                if let onOpen {
                    // A dirty editor can decline the switch after registration.
                    self?.loadInventory()
                    onOpen(project)
                } else {
                    self?.selectProject(project, loadVMs: loadVMs)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.failure(error, operation: .openProject, state: \.inventoryState)
                onError?(error)
            }
        }
    }

    public func selectProject(_ project: SupervisorProject?, loadVMs: Bool = true) {
        guard active else { return }
        clearVMSelection()
        loadsVMs = loadVMs
        selectedProject = project
        vms = []
        loadInventory()
    }

    public func selectVM(_ id: String?) {
        guard active, selectedVMID != id else { return }
        clearVMSelection()
        selectedVMID = id
        if let id { loadDetail(id) }
    }

    public func selectSource(_ name: String?) {
        guard active, name == nil || sources.contains(where: { $0.name == name }) else { return }
        autoSelectSource = false
        preferredSource = name
        setSource(name)
    }

    private func clearVMSelection() {
        detailTask?.cancel()
        detailTask = nil
        endStream()
        selectedVMID = nil
        inspection = nil
        sources = []
        detailState = .idle
        preferredSource = nil
        autoSelectSource = true
    }

    private func loadInventory() {
        inventoryTask?.cancel()
        inventoryState = .loading
        inventoryTask = Task { [weak self, api, selectedProject, loadsVMs, pollInterval, retryInterval] in
            while !Task.isCancelled {
                var interval = pollInterval
                do {
                    async let registry = api.listProjects()
                    if loadsVMs {
                        let rows = try await api.listVMs(project: selectedProject)
                        try Task.checkCancellation()
                        self?.vms = rows
                    }
                    let entries = try await registry
                    try Task.checkCancellation()
                    guard self != nil else { return }
                    self?.projects = entries
                    self?.inventoryState = .ready
                } catch {
                    guard !Task.isCancelled, self != nil else { return }
                    self?.failure(error, operation: .inventory, state: \.inventoryState)
                    if SupervisorClient.isTransient(error) { interval = retryInterval }
                }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    private func loadDetail(_ id: String) {
        detailTask?.cancel()
        detailState = .loading
        detailTask = Task { [weak self, api, pollInterval, retryInterval] in
            while !Task.isCancelled {
                var interval = pollInterval
                do {
                    let latest: VMInspection
                    if let declared = self?.vms.first(where: { $0.id == id && !$0.present }) {
                        latest = VMInspection(vm: declared)
                    } else {
                        latest = try await api.inspectVM(id)
                    }
                    try Task.checkCancellation()
                    guard self != nil else { return }
                    self?.inspection = latest
                    // A stopped or missing guest is a normal inventory entry.
                    // Probe guest services only on a running VM.
                    let published = latest.supports("guest_publish")
                        ? try await api.logSources(vmID: id) : []
                    try Task.checkCancellation()
                    self?.detailState = .ready
                    let journals = latest.supports("systemd") ? latest.journalUnits : []
                    let names = Set(journals + published.map(\.name))
                    self?.reconcileSources(names.sorted().map(GuestLogSource.init(name:)))
                } catch {
                    guard !Task.isCancelled, self != nil else { return }
                    self?.failure(error, operation: .inspection, state: \.detailState)
                    if SupervisorClient.isTransient(error) { interval = retryInterval }
                }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    private func reconcileSources(_ available: [GuestLogSource]) {
        sources = available
        let current = preferredSource ?? selectedSource
        if let current, available.contains(where: { $0.name == current }) {
            setSource(current)
        } else {
            setSource(autoSelectSource ? available.first?.name : nil)
        }
    }

    private func endStream() {
        streamID = UUID()
        logTask?.cancel()
        logTask = nil
        selectedSource = nil
        logState = .idle
        lines = []
    }

    private func setSource(_ name: String?) {
        guard selectedSource != name || (name != nil && logTask == nil) else { return }
        endStream()
        guard let id = selectedVMID, let name else { return }
        selectedSource = name
        logState = .loading
        let generation = streamID
        logTask = Task { [weak self, api, retryInterval] in
            while !Task.isCancelled {
                do {
                    try await api.subscribeLogs(vmID: id, source: name, onDisconnect: { [weak self] error in
                        await self?.disconnected(error, generation: generation)
                    }, onSnapshot: { [weak self] snapshot in
                        try await self?.receive(snapshot: snapshot, generation: generation)
                    }, onLine: { [weak self] line in
                        try await self?.receive(line: line, generation: generation)
                    })
                    try Task.checkCancellation()
                    throw SupervisorProtocolError.streamClosed
                } catch {
                    guard !Task.isCancelled, let model = self, model.streamID == generation else { return }
                    model.failure(error, operation: .liveLogs, state: \.logState)
                    if !SupervisorClient.isTransient(error) {
                        // Discovery will recheck the selected publisher on the
                        // next detail refresh (it may be republishing after boot).
                        model.logTask = nil
                        return
                    }
                }
                do { try await Task.sleep(for: retryInterval) } catch { return }
            }
        }
    }

    private func disconnected(_ error: any Error, generation: UUID) {
        guard streamID == generation, !Task.isCancelled else { return }
        failure(error, operation: .liveLogs, state: \.logState)
    }

    private func failure(_ error: any Error, operation: DiagnosticOperation,
                         state: ReferenceWritableKeyPath<ProjectWindowModel, ProjectWindowState>) {
        let issue = DiagnosticIssue(error)
        let next: ProjectWindowState = SupervisorClient.isTransient(error) ? .offline(issue.reason) : .failed(issue.reason)
        if self[keyPath: state] != next { reportFailure?(operation, issue) }
        self[keyPath: state] = next
    }

    private func receive(snapshot: [GuestLogLine], generation: UUID) throws {
        try Task.checkCancellation()
        guard streamID == generation else { throw CancellationError() }
        var seen = Set<GuestLogLine.ID>()
        lines = Array(snapshot.filter { seen.insert($0.id).inserted }.suffix(400))
        logState = .ready
    }

    private func receive(line: GuestLogLine, generation: UUID) throws {
        try Task.checkCancellation()
        guard streamID == generation else { throw CancellationError() }
        // The socket is already open during the snapshot. Its queued events
        // may even predate the first row of the latest 400-line snapshot.
        if let index = line.index,
           let previous = lines.last(where: { $0.session == line.session && $0.index != nil })?.index,
           index <= previous { return }
        if lines.count == 400 { lines.removeFirst() }
        lines.append(line)
    }
}
