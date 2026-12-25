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
    public private(set) var history: [GuestLogLine]?
    private var pausedLines: [GuestLogLine]?
    // Reconnect snapshots may overlap or omit events. Count only accepted live lines.
    public private(set) var unseenLogCount = 0
    public private(set) var historyState: ProjectWindowState = .idle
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
    private var exhaustedCursor: GuestLogLine.ID?
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var logTask: Task<Void, Never>?
    @ObservationIgnored private var streamID = UUID()
    @ObservationIgnored private var lastStreamIssue: DiagnosticIssue?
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

    /// Registers the folder and selects its project. A rejected folder goes to
    /// `onError` and leaves the inventory running.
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
                self?.reportFailure?(.openProject, DiagnosticIssue(error))
                self?.loadInventory()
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

    public var displayedLines: [GuestLogLine] { history ?? pausedLines ?? lines }
    public var isFollowingLogs: Bool { history == nil && pausedLines == nil }

    public func pauseLogFollowing() {
        guard selectedSource != nil, isFollowingLogs else { return }
        pausedLines = lines
    }

    public var supportsLogHistory: Bool {
        sources.first { $0.name == selectedSource }?.kind == .iwatch
    }

    public var canLoadOlder: Bool {
        guard supportsLogHistory, logState == .ready, historyState != .loading,
              let first = displayedLines.first, let index = first.index else { return false }
        return index > 0 && first.id != exhaustedCursor
    }

    public func loadOlder() {
        let window = displayedLines
        guard canLoadOlder, let vmID = selectedVMID, let source = selectedSource,
              let first = window.first, let before = first.index else { return }
        pauseLogFollowing()
        historyState = .loading
        historyTask = Task { [weak self, api] in
            do {
                let page = try await api.olderLogLines(vmID: vmID, source: source, before: before)
                try Task.checkCancellation()
                guard let self else { return }
                // Publishers may ignore the cursor, overlap pages or restart their index.
                var seen = Set(window.map(\.id))
                let older = page.filter { line in
                    guard line.session == first.session, let index = line.index, index >= 0, index < before
                    else { return false }
                    return seen.insert(line.id).inserted
                }
                if older.isEmpty {
                    exhaustedCursor = first.id
                } else {
                    history = Array((older.suffix(100) + window).prefix(400))
                    pausedLines = nil
                }
                historyState = .ready
            } catch {
                guard !Task.isCancelled else { return }
                self?.failure(error, operation: .liveLogs, state: \.historyState)
            }
        }
    }

    public func returnToLive() {
        cancelHistoryRequest()
        history = nil
        pausedLines = nil
        unseenLogCount = 0
        exhaustedCursor = nil
    }

    private func cancelHistoryRequest() {
        historyTask?.cancel()
        historyTask = nil
        historyState = .idle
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
            guard !Task.isCancelled else { return }
            let updates = (api as? SupervisorClient)?.subscribeEvents { $0.affectsInventory }
                ?? SupervisorEventSubscription()
            defer { updates.cancel() }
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
                await updates.waitForRefresh(upTo: interval)
            }
        }
    }

    private func loadDetail(_ id: String) {
        detailTask?.cancel()
        detailState = .loading
        detailTask = Task { [weak self, api, pollInterval, retryInterval] in
            let updates = (api as? SupervisorClient)?.subscribeEvents { $0.data.vm_id == id }
                ?? SupervisorEventSubscription()
            defer { updates.cancel() }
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
                    let publishedNames = Set(published.map(\.name))
                    let builtins = Set(journals).subtracting(publishedNames)
                    let available = published + builtins.map { GuestLogSource(name: $0, kind: .journald) }
                    self?.reconcileSources(available.sorted { $0.name < $1.name })
                } catch {
                    guard !Task.isCancelled, self != nil else { return }
                    self?.failure(error, operation: .inspection, state: \.detailState)
                    if SupervisorClient.isTransient(error) { interval = retryInterval }
                }
                await updates.waitForRefresh(upTo: interval)
            }
        }
    }

    private func reconcileSources(_ available: [GuestLogSource]) {
        let current = preferredSource ?? selectedSource
        if let old = sources.first(where: { $0.name == selectedSource }),
           let new = available.first(where: { $0.name == old.name }), old.kind != new.kind {
            endStream()
        }
        sources = available
        if let current, available.contains(where: { $0.name == current }) {
            setSource(current)
        } else {
            setSource(autoSelectSource ? available.first?.name : nil)
        }
    }

    private func endStream() {
        returnToLive()
        streamID = UUID()
        logTask?.cancel()
        logTask = nil
        selectedSource = nil
        lastStreamIssue = nil
        logState = .idle
        lines = []
    }

    private func setSource(_ name: String?) {
        guard selectedSource != name || (name != nil && logTask == nil) else { return }
        if selectedSource == name {
            // Discovery is retrying the same publisher after a failed subscription.
            streamID = UUID()
        } else {
            endStream()
        }
        guard let id = selectedVMID, let name else { return }
        if selectedSource != name { logState = .loading }
        selectedSource = name
        let generation = streamID
        logTask = Task { [weak self, api, retryInterval] in
            while !Task.isCancelled {
                do {
                    try await api.subscribeLogs(vmID: id, source: name, onDisconnect: { [weak self] error in
                        await self?.disconnected(error, generation: generation)
                    }, onOpen: { [weak self] in
                        try await self?.opened(generation: generation)
                    }, onLine: { [weak self] line in
                        try await self?.receive(line: line, generation: generation)
                    })
                    try Task.checkCancellation()
                    throw SupervisorProtocolError.streamClosed
                } catch {
                    guard !Task.isCancelled, let model = self, model.streamID == generation else { return }
                    model.streamFailure(error)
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
        streamFailure(error)
    }

    private func streamFailure(_ error: any Error) {
        let issue = DiagnosticIssue(error)
        logState = SupervisorClient.isTransient(error) ? .offline(issue.reason) : .failed(issue.reason)
        // Retrying a publisher may receive the same error after a fresh snapshot.
        // Wait for a valid live event before reporting that error again.
        if lastStreamIssue != issue {
            lastStreamIssue = issue
            reportFailure?(.liveLogs, issue)
        }
    }

    private func failure(_ error: any Error, operation: DiagnosticOperation,
                         state: ReferenceWritableKeyPath<ProjectWindowModel, ProjectWindowState>) {
        let issue = DiagnosticIssue(error)
        let next: ProjectWindowState = SupervisorClient.isTransient(error) ? .offline(issue.reason) : .failed(issue.reason)
        if self[keyPath: state] != next { reportFailure?(operation, issue) }
        self[keyPath: state] = next
    }

    /// A (re)connected stream replays its tail next. Known lines stay, so a
    /// reconnect neither blanks the view nor counts the replay as new.
    private func opened(generation: UUID) throws {
        try Task.checkCancellation()
        guard streamID == generation else { throw CancellationError() }
        cancelHistoryRequest()
        logState = .ready
    }

    private func receive(line: GuestLogLine, generation: UUID) throws {
        try Task.checkCancellation()
        guard streamID == generation else { throw CancellationError() }
        guard !isKnown(line) else { return }
        // Only a new line proves recovery; a replay may precede the same failure.
        lastStreamIssue = nil
        if lines.count == 400 { lines.removeFirst() }
        lines.append(line)
        if !isFollowingLogs { unseenLogCount += 1 }
    }

    /// Replays repeat lines already shown. Publisher indexes only grow within
    /// a session, so an older index is a replayed or evicted line.
    private func isKnown(_ line: GuestLogLine) -> Bool {
        switch line.id {
        case .cursor:
            return lines.contains { $0.id == line.id }
        case .indexed(let session, let index):
            let previous = lines.last { shown in
                if case .indexed(session, _) = shown.id { true } else { false }
            }
            return previous?.index.map { index <= $0 } ?? false
        case .unindexed:
            return false
        }
    }
}
