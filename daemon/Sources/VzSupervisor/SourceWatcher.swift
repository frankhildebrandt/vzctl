import Foundation
import VzDaemonKit

/// Paces Git source checks of registered stacks: re-inspects a stack when its
/// config changes, fetches every `poll_seconds`, starts an update job when
/// auto-apply is on, and clears a failed update once the stack has caught up.
/// Every Git and journal decision belongs to `vzctl stack sources …`.
final class SourceWatcher: @unchecked Sendable {
    enum JobOutcome: Equatable, Sendable {
        case running
        case succeeded(JSONValue?)
        case failed(String)
        /// The job runner no longer knows the job: the supervisor stopped while it ran.
        case lost
    }

    /// Side effects, injectable for tests.
    struct Backend: Sendable {
        var stacks: @Sendable () -> [StackRegistryRecord]
        /// Modification time of the stack config; `nil` when it is missing.
        var configStamp: @Sendable (_ stackPath: String) -> Date?
        /// Envelope of `vzctl stack sources <status|fetch> -C <path> --format json`;
        /// stops the process once `cancelled` returns true.
        var run: @Sendable (_ action: String, _ stackPath: String, _ cancelled: @escaping @Sendable () -> Bool) throws -> JSONValue
        /// Starts `stack sources update` as a REST job and returns its id.
        var startUpdate: @Sendable (_ stack: StackRegistryRecord, _ confirm: Bool, _ trustedHooks: String?) throws -> String
        /// Envelope of `vzctl plan -C <path> --format json` (drift and incomplete journal).
        var plan: @Sendable (_ stackPath: String, _ cancelled: @escaping @Sendable () -> Bool) throws -> JSONValue
        var jobOutcome: @Sendable (_ jobID: String) -> JobOutcome
        var settings: @Sendable (_ stackID: String) -> StackSourcesSettings
        var saveSettings: @Sendable (_ settings: StackSourcesSettings, _ stackID: String) -> Void
    }

    typealias Event = @Sendable (String, [String: JSONValue]) -> Void

    /// In-memory view of one stack; settings and pending updates persist in SQLite.
    struct Tracked {
        /// Config stamp of the last `status` run; `nil` forces a new inspection.
        var inspectedStamp: Date??
        var interval: TimeInterval?
        var nextFetch = Date.distantPast
        var fetchRequested = false
        var status: JSONValue?
        var lastFetchAt: Date?
        var lastError: String?
        var updateJob: String?
        /// The persisted update job was adopted after a (re)start.
        var restored = false
    }

    private let lock = NSLock()
    /// Serializes read-modify-write of the persisted settings between REST and the cycle.
    private let settingsLock = NSLock()
    private let backend: Backend
    private let event: Event
    private let interval: TimeInterval
    private var tracked: [String: Tracked] = [:]
    private var activePaths: Set<String> = []
    private var running: DispatchGroup?
    private var stopped = false
    private var timer: DispatchSourceTimer?

    init(backend: Backend, interval: TimeInterval = 30, event: @escaping Event) {
        self.backend = backend
        self.interval = interval
        self.event = event
    }

    func start() {
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "vzctl.sources.timer"))
        let shouldStart = lock.withLock { () -> Bool in
            guard timer == nil, !stopped else { return false }
            timer = source
            return true
        }
        guard shouldStart else { return }
        source.schedule(deadline: .now() + 2, repeating: interval)
        source.setEventHandler { [weak self] in self?.tick() }
        source.resume()
    }

    /// Cancels the timer and waits briefly for a running cycle.
    func stop() {
        let (source, cycle) = lock.withLock { () -> (DispatchSourceTimer?, DispatchGroup?) in
            stopped = true
            defer { timer = nil }
            return (timer, running)
        }
        source?.cancel()
        _ = cycle?.wait(timeout: .now() + 5)
    }

    /// Schedules one cycle on a background queue.
    func tick(now: Date = Date()) {
        DispatchQueue.global(qos: .utility).async { [self] in runCycle(now: now) }
    }

    /// Runs one cycle over all stacks on the calling thread; returns at once
    /// while another cycle is active or after `stop()`.
    func runCycle(now: Date = Date()) {
        let group: DispatchGroup? = lock.withLock {
            guard !stopped, running == nil else { return nil }
            let group = DispatchGroup()
            group.enter()
            running = group
            return group
        }
        guard let group else { return }
        defer {
            lock.withLock { running = nil }
            group.leave()
        }
        let stacks = backend.stacks()
        forget(except: Set(stacks.map(\.id)))
        for stack in stacks {
            guard beginActivity(at: stack.path) else { continue }
            defer { endActivity(at: stack.path) }
            cycle(stack, now: now)
        }
    }

    // MARK: - Manual control (REST)

    /// Fetches on the next cycle, even when paused or without `poll`.
    func requestFetch(stackID: String) {
        mutate(stackID) { $0.fetchRequested = true }
    }

    /// Starts an update job; `confirm` applies breaking plans and runs the
    /// current hooks. Throws when another lifecycle job of the stack is active.
    @discardableResult
    func startUpdate(_ stack: StackRegistryRecord, confirm: Bool, trustHooks: String? = nil) throws -> String {
        try withActivity(for: stack) {
            try launchUpdate(stack, confirm: confirm, trustHooks: trustHooks)
        }
    }

    /// Refreshes the local snapshot before another source check can start.
    func withWorktreeMutation(_ stack: StackRegistryRecord, _ run: () throws -> Void) throws {
        try withActivity(for: stack) {
            defer { inspect(stack, stamp: backend.configStamp(stack.path)) }
            try run()
        }
    }

    private func launchUpdate(_ stack: StackRegistryRecord, confirm: Bool, trustHooks: String? = nil) throws -> String {
        guard !SourceWatcherSnapshot.hasTemporaryCheckout(state(stack.id).status) else {
            throw RestRouteError(409, .sourceTemporaryCheckout, "return to the original Git branch before updating sources")
        }
        let trusted = trustHooks ?? backend.settings(stack.id).trustedHooksHash
        let job = try backend.startUpdate(stack, confirm, trusted)
        _ = updateSettings(stackID: stack.id) { settings in
            if let trustHooks { settings.trustedHooksHash = trustHooks }
            settings.updateJob = StackSourcesUpdateJob(id: job, startedAt: Date())
        }
        mutate(stack.id) { $0.updateJob = job }
        return job
    }

    func updateSettings(stackID: String, _ change: (inout StackSourcesSettings) -> Void) -> StackSourcesSettings {
        settingsLock.withLock {
            var settings = backend.settings(stackID)
            change(&settings)
            backend.saveSettings(settings, stackID)
            return settings
        }
    }

    /// Current view of a stack. A finished update job is recorded first, so
    /// its result shows at once instead of after the next cycle.
    func snapshot(_ stack: StackRegistryRecord) -> JSONValue {
        if collectFinishedUpdate(stack) { tick() }
        let settings = backend.settings(stack.id)
        let state = state(stack.id)
        return SourceWatcherSnapshot.json(settings: settings, tracked: state)
    }

    // MARK: - Cycle

    private func cycle(_ stack: StackRegistryRecord, now: Date) {
        restoreUpdateJob(stack)
        collectFinishedUpdate(stack)
        let stamp = backend.configStamp(stack.path)
        let inspects = state(stack.id).inspectedStamp != .some(stamp)
        if inspects { inspect(stack, stamp: stamp) }
        let settings = backend.settings(stack.id)
        let current = state(stack.id)
        let due = current.interval.map { _ in current.nextFetch <= now && !settings.isPaused(at: now) } ?? false
        let fetches = due || current.fetchRequested
        if fetches {
            refresh(stack, action: "fetch")
            mutate(stack.id) { tracked in
                tracked.fetchRequested = false
                tracked.lastFetchAt = now
                tracked.nextFetch = now.addingTimeInterval(tracked.interval ?? 0)
            }
            autoUpdate(stack, settings: settings, now: now)
        }
        if inspects || fetches {
            let refreshed = state(stack.id)
            if refreshed.lastError == nil { clearSettledFailure(stack, sources: refreshed.status) }
        }
    }

    /// The tracked job lives in memory; after a restart the persisted one is
    /// adopted once, so a job lost with the old process is collected as failed.
    private func restoreUpdateJob(_ stack: StackRegistryRecord) {
        guard !state(stack.id).restored else { return }
        let persisted = backend.settings(stack.id).updateJob
        mutate(stack.id) { tracked in
            tracked.restored = true
            if tracked.updateJob == nil { tracked.updateJob = persisted?.id }
        }
    }

    /// A failed apply needs no attention once the stack caught up by other
    /// means: every source up to date, no incomplete journal and no drift.
    private func clearSettledFailure(_ stack: StackRegistryRecord, sources: JSONValue?, afterUpdate: Bool = false) {
        let pending = backend.settings(stack.id).pending
        guard SourceWatcherSnapshot.clearsWhenSettled(pending, afterUpdate: afterUpdate),
              state(stack.id).updateJob == nil,
              SourceWatcherSnapshot.allUpToDate(sources),
              let plan = try? backend.plan(stack.path, { [self] in lock.withLock { stopped } }),
              SourceWatcherSnapshot.isSettled(plan)
        else { return }
        let updated = updateSettings(stackID: stack.id) { settings in
            if settings.pending == pending, settings.updateJob == nil { settings.pending = nil }
        }
        guard updated.pending == nil else { return }
        event("stack.sources.pending_cleared", [
            "stackId": .string(stack.id),
            "reason": .string("sources up to date, no incomplete journal and no drift"),
        ])
    }

    private func inspect(_ stack: StackRegistryRecord, stamp: Date?) {
        let refreshed = refresh(stack, action: "status")
        mutate(stack.id) { $0.inspectedStamp = refreshed ? .some(stamp) : nil }
    }

    @discardableResult
    private func refresh(_ stack: StackRegistryRecord, action: String) -> Bool {
        let previous = state(stack.id).status
        do {
            let envelope = try backend.run(action, stack.path) { [self] in lock.withLock { stopped } }
            mutate(stack.id) { tracked in
                tracked.status = envelope
                tracked.lastError = nil
                tracked.interval = envelope.objectFields?["poll_seconds"]?.numberValue
            }
            publishChanges(stack, from: previous, to: envelope)
            return true
        } catch {
            mutate(stack.id) { $0.lastError = Self.message(error) }
            return false
        }
    }

    private func autoUpdate(_ stack: StackRegistryRecord, settings: StackSourcesSettings, now: Date) {
        let current = state(stack.id)
        guard settings.autoApply, !settings.isPaused(at: now),
              !SourceWatcherSnapshot.blocksAutoApply(settings.pending),
              current.updateJob == nil, SourceWatcherSnapshot.hasUpdate(current.status),
              !SourceWatcherSnapshot.hasTemporaryCheckout(current.status)
        else { return }
        _ = try? launchUpdate(stack, confirm: false) // A busy stack is retried next fetch.
    }

    /// Records the result of a finished update job once (cycle and REST may
    /// race): a gated update stays pending until a confirmed update applies
    /// it; a failed one until an update succeeds or the stack caught up.
    /// Returns whether this call recorded it.
    @discardableResult
    private func collectFinishedUpdate(_ stack: StackRegistryRecord) -> Bool {
        guard let job = state(stack.id).updateJob else { return false }
        let outcome = backend.jobOutcome(job)
        guard outcome != .running, claim(job, of: stack.id) else { return false }
        let started = backend.settings(stack.id).updateJob.flatMap { $0.id == job ? $0 : nil }
        let finished = SourceWatcherSnapshot.finishedUpdate(outcome, startedAt: started?.startedAt, at: Date())
        _ = updateSettings(stackID: stack.id) { settings in
            if let pending = finished.pending { settings.pending = pending }
            if settings.updateJob?.id == job { settings.updateJob = nil }
        }
        event("stack.sources.update_finished", [
            "stackId": .string(stack.id), "jobId": .string(job),
            "result": .string(finished.result), "reason": finished.reason.map(JSONValue.string) ?? .null,
        ])
        if finished.result == "up_to_date", case let .succeeded(payload) = outcome {
            clearSettledFailure(stack, sources: payload, afterUpdate: true)
        }
        return true
    }

    /// Clears the job if it is still the tracked one and forces a new
    /// inspection, because the update moved HEADs.
    private func claim(_ job: String, of stackID: String) -> Bool {
        lock.withLock {
            guard var value = tracked[stackID], value.updateJob == job else { return false }
            value.updateJob = nil
            value.inspectedStamp = nil
            tracked[stackID] = value
            return true
        }
    }

    private func publishChanges(_ stack: StackRegistryRecord, from old: JSONValue?, to new: JSONValue) {
        let summary = SourceWatcherSnapshot.semantic(new)
        guard SourceWatcherSnapshot.semantic(old) != summary else { return }
        event("stack.sources.status_changed", ["stackId": .string(stack.id), "sources": summary])
        if SourceWatcherSnapshot.hasUpdate(new), !SourceWatcherSnapshot.hasUpdate(old) {
            event("stack.sources.update_available", ["stackId": .string(stack.id)])
        }
    }

    private static func message(_ error: Error) -> String {
        if case let ReconcileRPCError.invalid(message) = error { return message }
        return String(describing: error)
    }

    // MARK: - State

    private func withActivity<T>(for stack: StackRegistryRecord, _ run: () throws -> T) throws -> T {
        guard beginActivity(at: stack.path) else {
            throw RestRouteError(409, .sourceBusy, "another Git source operation is active for this project")
        }
        defer { endActivity(at: stack.path) }
        return try run()
    }

    private func beginActivity(at path: String) -> Bool {
        lock.withLock { !stopped && activePaths.insert(path).inserted }
    }

    private func endActivity(at path: String) {
        lock.withLock { _ = activePaths.remove(path) }
    }

    private func state(_ stackID: String) -> Tracked {
        lock.withLock { tracked[stackID] ?? Tracked() }
    }

    private func mutate(_ stackID: String, _ change: (inout Tracked) -> Void) {
        lock.withLock {
            var value = tracked[stackID] ?? Tracked()
            change(&value)
            tracked[stackID] = value
        }
    }

    private func forget(except stackIDs: Set<String>) {
        lock.withLock { tracked = tracked.filter { stackIDs.contains($0.key) } }
    }
}
