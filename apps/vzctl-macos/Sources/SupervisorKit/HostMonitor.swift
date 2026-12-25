import Foundation
import Observation

/// One app-wide, read-only view of the host for the sidebar, menu bar and
/// quick open. It runs while at least one of them is on screen.
@MainActor @Observable
public final class HostMonitor {
    public private(set) var projects: [SupervisorProject] = []
    public private(set) var state: ProjectWindowState = .idle
    /// Per project: Git sources with an update; a pending update counts as one.
    public private(set) var sourceUpdates: [String: Int] = [:]
    /// Volumes and places of VM disks; nil with a supervisor that has no such route.
    public private(set) var storage: StorageStatus?
    public let client: SupervisorClient
    public let operations: ProjectOperationStore
    private let interval: Duration
    @ObservationIgnored private var consumers = 0
    @ObservationIgnored private var reader: Task<Void, Never>?

    public init(client: SupervisorClient, operations: ProjectOperationStore, interval: Duration = .seconds(20)) {
        self.client = client
        self.operations = operations
        self.interval = interval
    }

    /// Keeps reading without an open window.
    public var background = false {
        didSet {
            guard background != oldValue else { return }
            if background { startIfNeeded() } else { stopIfUnused() }
        }
    }

    /// Lives as long as the calling view's task.
    public func watch() async {
        consumers += 1
        startIfNeeded()
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        consumers -= 1
        stopIfUnused()
    }

    private func stopIfUnused() {
        guard consumers == 0, !background else { return }
        reader?.cancel()
        reader = nil
    }

    public func operations(for project: SupervisorProject) -> ProjectOperations {
        operations.operations(for: project, client: client)
    }

    public func refresh() async {
        do {
            let registry = try await client.listProjects()
            try Task.checkCancellation()
            projects = registry
            state = .ready
        } catch {
            guard !Task.isCancelled else { return }
            let issue = DiagnosticIssue(error)
            state = SupervisorClient.isTransient(error) ? .offline(issue.reason) : .failed(issue.reason)
            return
        }
        storage = try? await client.storageStatus()
        // A project page may have read the same status a moment ago.
        for project in projects {
            let operations = operations(for: project)
            if let age = operations.statusDate?.timeIntervalSinceNow, age > -1 { continue }
            await operations.refreshStatus()
            guard !Task.isCancelled else { return }
        }
        await refreshSources()
    }

    /// Stacks without sources, or supervisors without the route, add nothing.
    private func refreshSources() async {
        var counts: [String: Int] = [:]
        for project in projects {
            let sources = try? await client.stackSources(project.id)
            guard !Task.isCancelled else { return }
            guard let sources else { continue }
            let count = sources.sources.filter { $0.state == .updateAvailable }.count
            if count > 0 || sources.pending != nil { counts[project.id] = max(count, 1) }
        }
        sourceUpdates = counts
    }

    private func startIfNeeded() {
        guard reader == nil else { return }
        if state == .idle { state = .loading }
        reader = Task { [weak self, client, interval] in
            let updates = client.subscribeEvents { _ in true }
            defer { updates.cancel() }
            while !Task.isCancelled {
                await self?.refresh()
                // Bound the load of an event burst during an apply.
                do { try await Task.sleep(for: min(interval, .seconds(2))) } catch { return }
                await updates.waitForRefresh(upTo: interval)
            }
        }
    }
}
