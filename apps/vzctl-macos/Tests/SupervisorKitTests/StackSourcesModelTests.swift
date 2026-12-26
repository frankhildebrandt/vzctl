import Foundation
import Testing
@testable import SupervisorKit

private let hash = String(repeating: "cd", count: 32)

/// Snapshot JSON with the parts the model decides on.
private func snapshot(state: String = "update_available", pending: String = "null", trusted: Bool = false,
                      lastFetch: String = "2026-12-08T09:00:00Z", activeJob: String? = nil,
                      temporary: Bool = false) -> StackSources {
    let job = activeJob.map {
        #"{"jobId":"\#($0)","projectId":"s1","projectPath":"/lab","operation":"sources.update","status":"running"}"#
    } ?? "null"
    let checkout = temporary ? #""branch":null,"temporary_branch":"topic","return_branch":"main""#
                             : #""branch":"main""#
    let json = #"""
    {"autoApply":false,"pausedUntil":null,"trustedHooksHash":\#(trusted ? "\"\(hash)\"" : "null"),
     "pending":\#(pending),"pollSeconds":300,"lastFetchAt":"\#(lastFetch)","lastError":null,"updateJobId":null,
     "sources":[{"name":"self","kind":"path","dir":"/lab","tracking":"auto",\#(checkout),"head":"aaa",
       "upstream":"origin/main","ahead":0,"behind":1,"dirty":false,"state":"\#(state)","commits":[]}],
     "hooks":{"self":{"postApply":["make lab-update"]}},"hooksHash":"\#(hash)","activeJob":\#(job)}
    """#
    return try! StackSources.decode(Data(json.utf8))
}

private let awaiting = #"""
{"result":"awaiting_confirmation","reason":"plan has 1 breaking action(s)",
 "breaking":[{"action":"recreate","kind":"vm","name":"web","breaking":true,"reason":"disk changed"}],"hooks_hash":null}
"""#

/// Scripted supervisor: reads return the queued snapshots in order; the last one repeats.
private final class FakeSources: StackSourcesAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var reads: [StackSources]
    private(set) var updates: [(confirm: Bool, trust: String?)] = []
    private(set) var changes: [StackSourcesChange] = []
    private(set) var resets: [String] = []
    private(set) var switches: [(String, String?)] = []
    private(set) var fetches = 0

    init(_ reads: StackSources...) { self.reads = reads }

    /// Replaces what the next reads return.
    func then(_ next: StackSources...) { lock.withLock { reads = next } }

    func stackSources(_ stackID: String) async throws -> StackSources {
        lock.withLock { reads.count > 1 ? reads.removeFirst() : reads[0] }
    }

    func fetchStackSources(_ stackID: String) async throws { lock.withLock { fetches += 1 } }

    func updateStackSources(_ stackID: String, confirm: Bool, trustHooks: String?) async throws -> String {
        lock.withLock { updates.append((confirm, trustHooks)); return "job-\(updates.count)" }
    }

    func changeStackSources(_ stackID: String, _ change: StackSourcesChange) async throws -> StackSources {
        lock.withLock { changes.append(change) }
        return try await stackSources(stackID)
    }

    func stackSourceBranches(_ stackID: String, source: String) async throws -> [StackSourceBranch] { [] }

    func resetStackSource(_ stackID: String, source: String) async throws -> StackSources {
        lock.withLock { resets.append(source) }
        return try await stackSources(stackID)
    }

    func switchStackSource(_ stackID: String, source: String, ref: String?) async throws -> StackSources {
        lock.withLock { switches.append((source, ref)) }
        return try await stackSources(stackID)
    }

    var journal: StackPlan.Journal?
    private(set) var journalReads = 0
    private(set) var recoveries: [StackOperation] = []

    func stackJournal(_ stackID: String) async throws -> StackPlan.Journal? {
        lock.withLock { journalReads += 1; return journal }
    }

    func recoverStackJournal(_ stackID: String, _ operation: StackOperation, journalID: String) async throws -> String {
        lock.withLock { recoveries.append(operation); return "job-r\(recoveries.count)" }
    }
}

private let failed = #"{"result":"failed","reason":"vzctl apply failed: incomplete journal j1","since":"2026-12-09T10:25:28Z"}"#

private func journal(resumable: Bool) -> StackPlan.Journal {
    let json = #"{"id":"j1","step":"ensure_ca_rollout","status":"failed","error":"No space left on device","resumable":\#(resumable)}"#
    return try! JSONDecoder().decode(StackPlan.Journal.self, from: Data(json.utf8))
}

@MainActor struct StackSourcesModelTests {
    @Test func failedUpdateReadsItsJournalOncePerFailure() async {
        let api = FakeSources(snapshot(state: "up_to_date", pending: failed))
        api.journal = journal(resumable: false)
        let model = StackSourcesModel(stackID: "s1", api: api)
        await model.refresh()
        await model.refresh()
        #expect(model.journal?.id == "j1")
        #expect(model.journal?.resumable == false)
        #expect(api.journalReads == 1)

        api.then(snapshot(state: "up_to_date"))
        await model.refresh()
        #expect(model.journal == nil)
    }

    @Test func resumeNeedsAResumableJournalButDiscardAlwaysWorks() async throws {
        let api = FakeSources(snapshot(state: "up_to_date", pending: failed))
        api.journal = journal(resumable: false)
        let model = StackSourcesModel(stackID: "s1", api: api)
        await model.refresh()
        let current = try #require(model.journal)
        await model.recoverJournal(.resume, confirmed: current)
        #expect(api.recoveries.isEmpty)
        await model.recoverJournal(.abort, confirmed: current)
        #expect(api.recoveries == [.abort])
    }

    @Test func aResumableJournalCanBeResumed() async throws {
        let api = FakeSources(snapshot(state: "up_to_date", pending: failed))
        api.journal = journal(resumable: true)
        let model = StackSourcesModel(stackID: "s1", api: api)
        await model.refresh()
        let current = try #require(model.journal)
        await model.recoverJournal(.resume, confirmed: current)
        #expect(api.recoveries == [.resume])
    }

    @Test func updateWithoutPendingStartsAGatedUpdate() async {
        let api = FakeSources(snapshot(), snapshot(activeJob: "job-1"))
        let model = StackSourcesModel(stackID: "s1", api: api)
        await model.refresh()
        #expect(model.canUpdate)
        await model.update()
        #expect(api.updates.count == 1 && api.updates[0].confirm == false)
        #expect(model.updating)
        #expect(!model.canUpdate)
    }

    @Test func ownUpdateStoppedAtTheGateOpensTheConfirmation() async {
        let api = FakeSources(snapshot(), snapshot(activeJob: "job-1"))
        let model = StackSourcesModel(stackID: "s1", api: api)
        await model.refresh()
        await model.update()
        api.then(snapshot(state: "up_to_date", pending: awaiting))
        await model.refresh()
        #expect(!model.updating)
        #expect(model.confirming?.cause == .awaiting)
        #expect(model.confirming?.breaking.first?.name == "web")
        #expect(model.confirming?.unapprovedHooks["self"]?.postApply == ["make lab-update"])
    }

    @Test func pendingUpdateAsksBeforeApplyingAndCanApproveHooks() async throws {
        let api = FakeSources(snapshot(state: "up_to_date", pending: awaiting))
        let model = StackSourcesModel(stackID: "s1", api: api)
        await model.refresh()
        #expect(model.canUpdate)
        await model.update()
        #expect(api.updates.isEmpty)
        let confirmation = try #require(model.confirming)
        api.then(snapshot(state: "up_to_date", pending: awaiting, activeJob: "job-1"))
        await model.confirm(confirmation, approveHooks: true)
        #expect(model.confirming == nil)
        #expect(model.updating)
        #expect(api.updates.count == 1 && api.updates[0].confirm && api.updates[0].trust == hash)
    }

    @Test func approvedHooksAreNotSentAgain() async throws {
        let api = FakeSources(snapshot(state: "up_to_date", pending: awaiting, trusted: true))
        let model = StackSourcesModel(stackID: "s1", api: api)
        await model.refresh()
        let confirmation = try #require(model.sources?.confirmation)
        #expect(confirmation.unapprovedHooks.isEmpty)
        await model.confirm(confirmation, approveHooks: true)
        #expect(api.updates.first?.trust == nil)
    }

    @Test func checkEndsWithTheNextFetch() async {
        let api = FakeSources(snapshot(state: "up_to_date"))
        let model = StackSourcesModel(stackID: "s1", api: api)
        await model.refresh()
        #expect(!model.canUpdate)
        await model.check()
        #expect(api.fetches == 1)
        #expect(model.checking)
        api.then(snapshot(lastFetch: "2026-12-08T09:05:00Z"))
        await model.refresh()
        #expect(!model.checking)
        #expect(model.canUpdate)
    }

    @Test func switchesAreSentAsSettingsChanges() async {
        let api = FakeSources(snapshot())
        let model = StackSourcesModel(stackID: "s1", api: api)
        await model.refresh()
        await model.setAutoApply(true)
        await model.pause(.forever)
        await model.approveHooks()
        await model.revokeHooks()
        await model.dismissPending()
        #expect(api.changes == [
            StackSourcesChange(autoApply: true), StackSourcesChange(pause: .forever),
            StackSourcesChange(trust: .grant(hash: hash)), StackSourcesChange(trust: .revoke),
            StackSourcesChange(dismissPending: true),
        ])
    }

    @Test func worktreeActionsSuspendUpdatesUntilTheOriginalBranchIsRestored() async throws {
        let api = FakeSources(snapshot(pending: awaiting))
        let model = StackSourcesModel(stackID: "s1", api: api)
        await model.refresh()
        let confirmation = try #require(model.sources?.confirmation)
        let topic = StackSourceBranch(ref: "refs/heads/topic", name: "topic")

        api.then(snapshot(state: "detached", pending: awaiting, temporary: true))
        #expect(await model.switchBranch(topic, for: "self"))
        #expect(model.sources?.sources.first?.temporaryBranch == "topic")
        #expect(!model.canUpdate)
        await model.update()
        await model.confirm(confirmation, approveHooks: true)
        #expect(api.updates.isEmpty && model.confirming == nil)

        await model.resetWorktree(for: "self")
        #expect(api.resets == ["self"])
        api.then(snapshot(pending: awaiting))
        #expect(await model.returnToOriginalBranch(for: "self"))
        #expect(api.switches.map(\.0) == ["self", "self"])
        #expect(api.switches.map(\.1) == ["refs/heads/topic", nil])
        #expect(model.canUpdate)
    }

    @Test func pauseUntilTomorrowEndsAtEightTheNextMorning() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Berlin"))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-08T22:30:00+01:00"))
        guard case let .until(date) = SourcesPauseChoice.tomorrow.pause(from: now, calendar: calendar) else {
            Issue.record("expected a time")
            return
        }
        #expect(ISO8601DateFormatter().string(from: date) == "2026-12-09T07:00:00Z")
        #expect(SourcesPauseChoice.indefinitely.pause(from: now) == .forever)
    }
}
