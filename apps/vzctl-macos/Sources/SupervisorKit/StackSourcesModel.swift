import Foundation
import Observation

/// View model of a stack's Git sources page: reads the watcher snapshot,
/// follows manual checks and updates, and changes the host-side switches.
/// Every Git and apply decision stays in the supervisor.
@MainActor @Observable
public final class StackSourcesModel {
    public let stackID: String
    public private(set) var sources: StackSources?
    public private(set) var readError: NativeMessage?
    public private(set) var actionError: NativeMessage?
    /// A request of this page is in flight.
    public private(set) var busy = false
    /// A manual check was requested and the watcher has not fetched yet.
    public private(set) var checking = false
    /// Set when the user's own update stopped at the gate; the page presents it.
    public var confirming: StackSourcesConfirmation?
    /// The incomplete journal behind a failed update, if any.
    public private(set) var journal: StackPlan.Journal?
    private let api: any StackSourcesAPI
    /// Pending marker and stack job the journal was read for.
    @ObservationIgnored private var journalKey: String?
    @ObservationIgnored private var fetchBaseline: Date??
    @ObservationIgnored private var checkDeadline = Date.distantPast
    @ObservationIgnored private var ownJob: String?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var updates: SupervisorEventSubscription?

    public init(stackID: String, api: any StackSourcesAPI) {
        self.stackID = stackID
        self.api = api
    }

    /// An update job of this stack is queued or running.
    public var updating: Bool {
        guard let job = sources?.activeJob, job.operation == .sourcesUpdate else { return ownJob != nil }
        return job.status == .queued || job.status == .running
    }

    /// Another stack job (apply, down …) blocks updates.
    public var stackBusy: Bool { sources?.activeJob != nil }

    public var canUpdate: Bool {
        guard let sources, !busy, !stackBusy, !sources.hasTemporaryCheckout else { return false }
        return sources.hasUpdate || sources.pending != nil
    }

    // MARK: Reading

    /// Reads until cancelled: every two seconds while a check or update is
    /// open, otherwise on `stack.sources.*` events or after `interval`.
    public func watch(interval: Duration = .seconds(15)) async {
        let events = (api as? SupervisorClient)?.subscribeEvents { [stackID] change in
            change.type.isStackSources && change.data.stackId == stackID
        } ?? SupervisorEventSubscription()
        updates = events
        defer { events.cancel(); updates = nil }
        while !Task.isCancelled {
            await refresh()
            await events.waitForRefresh(upTo: checking || updating ? .seconds(2) : interval)
        }
    }

    public func refresh() async {
        revision += 1
        let current = revision
        do {
            let latest = try await api.stackSources(stackID)
            guard !Task.isCancelled, revision == current else { return }
            apply(latest)
            readError = nil
            await readJournal(for: latest)
        } catch {
            if !Task.isCancelled, revision == current { readError = NativeMessage(error) }
        }
    }

    private func apply(_ latest: StackSources, now: Date = Date()) {
        sources = latest
        if checking, latest.lastFetchAt != fetchBaseline || now > checkDeadline { checking = false }
        guard let job = ownJob, latest.activeJob?.jobId != job else { return }
        ownJob = nil
        if let confirmation = latest.confirmation, confirmation.cause == .awaiting { confirming = confirmation }
    }

    /// Reads the journal only for a failed update, and again only when the
    /// failure or the stack job changed: `diff` runs a CLI worker. A failed
    /// read keeps the last journal and is retried on the next refresh.
    private func readJournal(for latest: StackSources) async {
        guard let pending = latest.pending, pending.failed else {
            journal = nil
            journalKey = nil
            return
        }
        let key = "\(pending.since ?? "")|\(latest.activeJob?.jobId ?? "")"
        guard key != journalKey else { return }
        do {
            let current = revision
            let pendingJournal = try await api.stackJournal(stackID)
            guard !Task.isCancelled, revision == current else { return }
            journal = pendingJournal
            journalKey = key
        } catch {}
    }

    // MARK: Actions

    /// `apply --resume` or `apply --abort` for the journal a failed update left.
    public func recoverJournal(_ operation: StackOperation, confirmed expected: StackPlan.Journal) async {
        guard !stackBusy, operation == .resume || operation == .abort else { return }
        if operation == .resume, !expected.resumable { return }
        await perform {
            // A different journal may have replaced the cached one without a new Git failure.
            defer { journalKey = nil }
            guard expected == journal, try await api.stackJournal(stackID) == expected,
                  expected == journal, !stackBusy else {
                throw NativeMessage("Das Journal hat sich geändert. Bitte den aktuellen Vorgang prüfen.",
                                    "The journal changed. Check the current operation.")
            }
            _ = try await api.recoverStackJournal(stackID, operation, journalID: expected.id)
        }
    }

    /// Asks the watcher to fetch now; `checking` ends with its next fetch.
    public func check() async {
        await perform {
            fetchBaseline = .some(sources?.lastFetchAt)
            checkDeadline = Date().addingTimeInterval(120)
            try await api.fetchStackSources(stackID)
            checking = true
        }
    }

    /// Opens the confirmation for a pending update, otherwise starts an
    /// ordinary update that the supervisor's gate may still stop.
    public func update() async {
        guard canUpdate else { return }
        if let confirmation = sources?.confirmation {
            confirming = confirmation
            return
        }
        await start(confirm: false, trust: nil)
    }

    /// Applies with consent; `approveHooks` stores the shown hooks' hash so
    /// later auto-updates may run the same commands.
    public func confirm(_ confirmation: StackSourcesConfirmation, approveHooks: Bool) async {
        confirming = nil
        guard canUpdate else { return }
        let trust = approveHooks && !confirmation.unapprovedHooks.isEmpty ? confirmation.hooksHash : nil
        await start(confirm: true, trust: trust)
    }

    public func setAutoApply(_ enabled: Bool) async { await change(.init(autoApply: enabled)) }
    public func pause(_ pause: StackSourcesChange.Pause) async { await change(.init(pause: pause)) }
    public func dismissPending() async { await change(.init(dismissPending: true)) }

    public func approveHooks() async {
        guard let hash = sources?.hooksHash else { return }
        await change(.init(trust: .grant(hash: hash)))
    }

    public func revokeHooks() async { await change(.init(trust: .revoke)) }

    public func branches(for source: String) async throws -> [StackSourceBranch] {
        try await api.stackSourceBranches(stackID, source: source)
    }

    public func resetWorktree(for source: String) async {
        guard !stackBusy else { return }
        await perform { accept(try await api.resetStackSource(stackID, source: source)) }
    }

    public func switchBranch(_ branch: StackSourceBranch, for source: String) async -> Bool {
        await switchBranch(ref: branch.ref, for: source)
    }

    public func returnToOriginalBranch(for source: String) async -> Bool {
        await switchBranch(ref: nil, for: source)
    }

    private func switchBranch(ref: String?, for source: String) async -> Bool {
        guard !stackBusy else { return false }
        return await perform { accept(try await api.switchStackSource(stackID, source: source, ref: ref)) }
    }

    /// A mutation's snapshot supersedes reads that were already in flight.
    private func accept(_ snapshot: StackSources) {
        revision += 1
        apply(snapshot)
    }

    private func start(confirm: Bool, trust: String?) async {
        await perform {
            ownJob = try await api.updateStackSources(stackID, confirm: confirm, trustHooks: trust)
        }
    }

    private func change(_ change: StackSourcesChange) async {
        await perform { apply(try await api.changeStackSources(stackID, change)) }
    }

    /// One request at a time; reads again afterwards so the page shows the result.
    @discardableResult
    private func perform(_ action: () async throws -> Void) async -> Bool {
        guard !busy else { return false }
        busy = true
        actionError = nil
        do { try await action() } catch { actionError = NativeMessage(error) }
        let succeeded = actionError == nil
        busy = false
        updates?.signal()
        await refresh()
        return succeeded
    }
}

/// Pause choices of the page, as times the supervisor stores.
public enum SourcesPauseChoice: CaseIterable, Sendable {
    case hour, tomorrow, indefinitely

    /// `tomorrow` ends at 08:00 local time on the next day.
    public func pause(from now: Date = Date(), calendar: Calendar = .current) -> StackSourcesChange.Pause {
        switch self {
        case .hour:
            return .until(now.addingTimeInterval(3600))
        case .tomorrow:
            let nextDay = calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86_400)
            return .until(calendar.date(bySettingHour: 8, minute: 0, second: 0, of: nextDay) ?? nextDay)
        case .indefinitely:
            return .forever
        }
    }
}
