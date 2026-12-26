import Foundation
import Observation

/// Window navigation owns the selection. The app owns accepted jobs, including
/// the interval between a user's confirmation and the HTTP acknowledgement.
@MainActor
public final class ProjectOperationStore {
    private struct Key: Hashable { let id, path: String }
    private var projects: [Key: ProjectOperations] = [:]
    /// Reports each finished job once, including those of projects without an open window.
    public var onFinish: ((ProjectOperations) -> Void)?
    public init() {}

    public func operations(for project: SupervisorProject, client: SupervisorClient) -> ProjectOperations {
        let key = Key(id: project.id, path: project.path)
        if let model = projects[key] { return model }
        let model = ProjectOperations(project: project, client: client)
        model.onFinish = { [weak self] in self?.onFinish?($0) }
        projects[key] = model
        return model
    }
}

@MainActor @Observable
public final class ProjectOperations {
    public let project: SupervisorProject
    public private(set) var status: StackStatus?
    public private(set) var statusError: NativeMessage?
    public private(set) var jobID: String?
    public private(set) var job: SupervisorJob?
    public private(set) var operation: StackOperation?
    public private(set) var operationError: NativeMessage?
    /// The running job could not be cancelled; polling it says nothing about this.
    public private(set) var cancelError: NativeMessage?
    public private(set) var busy = false
    public private(set) var statusIsCurrent = false
    public private(set) var cancelling = false
    @ObservationIgnored public private(set) var statusDate: Date?
    @ObservationIgnored public var onFinish: ((ProjectOperations) -> Void)?
    private var changedConfigJournalID: String?
    private let client: any StackOperationsAPI
    private let pollInterval: Duration
    @ObservationIgnored private var statusRevision = 0
    @ObservationIgnored private var publishedRevision = 0
    @ObservationIgnored private var jobUpdates: SupervisorEventSubscription?

    public init(project: SupervisorProject, client: any StackOperationsAPI, pollInterval: Duration = .seconds(1)) {
        self.project = project
        self.client = client
        self.pollInterval = pollInterval
    }

    public func refreshStatus() async {
        statusRevision += 1
        let revision = statusRevision
        do {
            let snapshot = try await client.stackStatus(project.id)
            guard !Task.isCancelled, revision > publishedRevision else { return }
            publishedRevision = revision
            statusDate = Date()
            status = snapshot
            statusError = nil
            statusIsCurrent = true
            discover(snapshot)
        } catch {
            guard !Task.isCancelled, revision > publishedRevision else { return }
            publishedRevision = revision
            statusError = NativeMessage(error)
            statusIsCurrent = false
        }
    }

    /// The view's task owns this subscription. An accepted job keeps its existing
    /// read-only monitor when the user leaves the page.
    public func watchStatus(interval: Duration = .seconds(5)) async {
        guard !Task.isCancelled else { return }
        let updates = (client as? SupervisorClient)?.subscribeEvents { [weak self] change in
            guard let self else { return false }
            if change.type == .vmState, let namespace = status?.inventory?.project, let id = change.data.vm_id {
                return id.hasPrefix(namespace + "/") || status?.inventory?.items.contains { $0.id == id } == true
            }
            if let stack = change.data.stack_id, let current = status?.inventory?.stack_id { return stack == current }
            // A step can arrive without stack_id, including after a missed start.
            // Only our project's status and already accepted job may be read.
            return true
        } ?? SupervisorEventSubscription()
        defer { updates.cancel() }
        while !Task.isCancelled {
            jobUpdates?.signal()
            await refreshStatus()
            await updates.waitForRefresh(upTo: interval)
        }
    }

    public func readPlan() async throws -> StackPlan {
        try await client.stackPlan(project.id)
    }

    public func readPurgePlan() async throws -> StackPurgePlan {
        try await client.stackPurgePlan(project.id)
    }

    public func allows(_ action: StackOperation) -> Bool {
        !busy && statusIsCurrent && permits(action, recovery: status?.recovery)
    }

    private func permits(_ action: StackOperation, recovery: StackStatus.Recovery?) -> Bool {
        guard recovery?.isActive(at: Date()) != true else { return false }
        switch action {
        case .resume:
            return recovery?.journal != nil && recovery?.journal?.id != changedConfigJournalID
        case .abort:
            return recovery?.journal != nil
        default:
            // Down can repair a stack whose diff (and thus journal lookup) failed.
            // Legacy or incomplete snapshots still use the server-side lease check.
            return recovery?.journal == nil
        }
    }

    public func submit(_ action: StackOperation, journalID: String?, force: Bool = false,
                       purgePlan: StackPurgePlan? = nil) {
        let confirmed = status?.recovery?.journal
        guard allows(action), journalID == confirmed?.id else { return }
        guard action == .purge ? purgePlan?.permitsRemoval(of: project.id) == true : purgePlan == nil else { return }
        busy = true
        operation = action
        jobID = nil
        job = nil
        operationError = nil
        cancelError = nil
        Task {
            // The confirmation may have been open while another client acquired
            // the lease or replaced the journal. Only the server grants ownership.
            do {
                let latest = try await client.stackStatus(project.id)
                statusRevision += 1
                publishedRevision = statusRevision
                status = latest
                statusIsCurrent = true
                statusError = nil
                if let active = latest.activeJob, active.matches(project) {
                    // Another window won admission while this confirmation was open.
                    observe(active, journalID: latest.recovery?.journal?.id)
                    return
                }
                guard permits(action, recovery: latest.recovery), confirmed == latest.recovery?.journal else {
                    operationError = NativeMessage("Journal oder Lease hat sich geändert. Bitte den aktuellen Vorgang prüfen.", "The journal or lease changed. Check the current operation.")
                    busy = false
                    return
                }
            } catch {
                operationError = NativeMessage("Auftrag nicht gesendet.", "Job was not submitted.")
                statusIsCurrent = false
                statusError = NativeMessage(error)
                busy = false
                return
            }
            do {
                let allowForce = action.allowsForce(mode: confirmed?.mode, purge: confirmed?.purge)
                let id = try await client.startStackOperation(action, projectID: project.id,
                                                              force: force && allowForce, journalID: journalID,
                                                              purgePlan: purgePlan)
                jobID = id
                await follow(id, journalID: journalID)
            } catch {
                if let failure = error as? SupervisorAPIError, (400..<500).contains(failure.status) {
                    operationError = NativeMessage(failure)
                } else {
                    operationError = NativeMessage("Auftrag unbestätigt. Bitte Journal und Lease prüfen.", "Job submission was not confirmed. Check the journal and lease.").appending(NativeMessage(error))
                }
            }
            await finishMonitoring()
        }
    }

    /// The supervisor decides whether the job can still be interrupted. Steps
    /// already applied stay in place and are recorded in the apply journal.
    public func cancelJob() {
        guard busy, !cancelling, let id = jobID else { return }
        cancelling = true
        cancelError = nil
        Task {
            do { try await client.cancelJob(id) }
            catch {
                // 409: the job ended while the confirmation was open.
                if (error as? SupervisorAPIError)?.status != 409 { cancelError = NativeMessage(error) }
                cancelling = false
            }
            jobUpdates?.signal()
        }
    }

    private func discover(_ snapshot: StackStatus) {
        if !busy, let active = snapshot.activeJob, active.matches(project), active.jobId != jobID {
            observe(active, journalID: snapshot.recovery?.journal?.id)
        }
    }

    private func finishMonitoring() async {
        statusIsCurrent = false
        await refreshStatus()
        busy = false
        cancelling = false
        cancelError = nil
        onFinish?(self)
        if statusIsCurrent, let status { discover(status) }
    }

    private func observe(_ active: StackStatus.ActiveJob, journalID: String?) {
        busy = true
        operation = active.operation
        operationError = nil
        job = nil
        jobID = active.jobId
        Task {
            await follow(active.jobId, journalID: journalID, expectedKind: active.operation.jobKind)
            await finishMonitoring()
        }
    }

    private func follow(_ id: String, journalID: String?, expectedKind: String? = nil) async {
        let updates = SupervisorEventSubscription()
        jobUpdates = updates
        defer { jobUpdates = nil; updates.cancel() }
        while true {
            do {
                let current = try await client.job(id)
                if let expectedKind, current.kind != expectedKind {
                    operationError = NativeMessage("Der Auftrag gehört nicht zum erwarteten Stack-Vorgang.",
                                                   "The job does not belong to the expected stack operation.")
                    return
                }
                job = current
                operationError = nil
                switch current.status {
                case .failed:
                    operationError = current.error.map(NativeMessage.init(verbatim:)) ?? NativeMessage("Der Supervisor meldet einen fehlgeschlagenen Auftrag.", "The supervisor reported that the job failed.")
                    if current.error?.contains("desired config changed") == true { changedConfigJournalID = journalID }
                    return
                case .succeeded: return
                case .queued, .running: break
                }
            } catch let error as SupervisorAPIError where error.status == 404 {
                operationError = NativeMessage("Job beim Supervisor nicht mehr vorhanden. Bitte Journal und Lease prüfen.", "The supervisor no longer has this job. Check the journal and lease.")
                return
            } catch {
                operationError = NativeMessage("Jobstatus unterbrochen.", "Job status updates interrupted.").appending(NativeMessage(error))
            }
            await updates.waitForRefresh(upTo: pollInterval)
            if Task.isCancelled { return }
        }
    }
}
