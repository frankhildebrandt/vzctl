import Foundation
import Testing
import VzDaemonKit
@testable import VzSupervisor

struct SourceWatcherTests {
    /// In-memory backend: one stack, scripted `stack sources` payloads and jobs.
    final class Fake: @unchecked Sendable {
        let lock = NSLock()
        var stamp: Date? = Date(timeIntervalSince1970: 1)
        var state = "up_to_date"
        var temporaryCheckout = false
        var poll: Double? = 300
        var calls: [String] = []
        var updates: [(confirm: Bool, trusted: String?)] = []
        var job: SourceWatcher.JobOutcome = .running
        var settings = StackSourcesSettings()
        var events: [String] = []

        let stack = StackRegistryRecord(id: "s1", path: "/tmp/lab", name: "lab", openedAt: "")

        func count(_ action: String) -> Int { lock.withLock { calls.filter { $0 == action }.count } }

        func payload() -> JSONValue {
            lock.withLock {
                var sources: [JSONValue] = [.object(["name": .string("self"), "state": .string(state)])]
                if temporaryCheckout {
                    sources.append(.object([
                        "name": .string("app"), "state": .string("detached"),
                        "temporary_branch": .string("topic"), "return_branch": .string("main"),
                    ]))
                }
                return .object([
                    "status": .string("ok"),
                    "poll_seconds": poll.map(JSONValue.number) ?? .null,
                    "sources": .array(sources),
                ])
            }
        }

        var backend: SourceWatcher.Backend {
            .init(
                stacks: { [self] in [stack] },
                configStamp: { [self] _ in lock.withLock { stamp } },
                run: { [self] action, _, _ in
                    lock.withLock { calls.append(action) }
                    return payload()
                },
                startUpdate: { [self] _, confirm, trusted in
                    lock.withLock { updates.append((confirm, trusted)) }
                    return "job-\(lock.withLock { updates.count })"
                },
                jobOutcome: { [self] _ in lock.withLock { job } },
                settings: { [self] _ in lock.withLock { settings } },
                saveSettings: { [self] value, _ in lock.withLock { settings = value } }
            )
        }
    }

    private func watcher(_ fake: Fake) -> SourceWatcher {
        SourceWatcher(backend: fake.backend) { type, _ in fake.lock.withLock { fake.events.append(type) } }
    }

    private func cycle(_ watcher: SourceWatcher, at seconds: TimeInterval) {
        watcher.runCycle(now: Date(timeIntervalSince1970: seconds))
    }

    @Test func inspectsOnConfigChangeAndFetchesEveryPollInterval() {
        let fake = Fake()
        let service = watcher(fake)
        cycle(service, at: 1000)
        #expect(fake.count("status") == 1)
        #expect(fake.count("fetch") == 1)
        cycle(service, at: 1100)
        #expect(fake.count("status") == 1)
        #expect(fake.count("fetch") == 1)
        cycle(service, at: 1300)
        #expect(fake.count("fetch") == 2)
        fake.lock.withLock { fake.stamp = Date(timeIntervalSince1970: 2) }
        cycle(service, at: 1310)
        #expect(fake.count("status") == 2)
    }

    @Test func withoutPollOnlyManualFetchesRun() {
        let fake = Fake()
        fake.poll = nil
        let service = watcher(fake)
        cycle(service, at: 1000)
        #expect(fake.count("fetch") == 0)
        service.requestFetch(stackID: "s1")
        cycle(service, at: 1001)
        #expect(fake.count("fetch") == 1)
    }

    @Test func pauseStopsPollingButNotManualFetches() {
        let fake = Fake()
        fake.settings.pausedUntil = .distantFuture
        let service = watcher(fake)
        cycle(service, at: 1000)
        #expect(fake.count("fetch") == 0)
        service.requestFetch(stackID: "s1")
        cycle(service, at: 1001)
        #expect(fake.count("fetch") == 1)
    }

    @Test func autoApplyStartsAnUpdateOnlyWhenEnabledAndAvailable() {
        let fake = Fake()
        fake.state = "update_available"
        let service = watcher(fake)
        cycle(service, at: 1000)
        #expect(fake.updates.isEmpty)
        #expect(fake.events.contains("stack.sources.update_available"))

        fake.lock.withLock { fake.settings.autoApply = true; fake.settings.trustedHooksHash = "h1" }
        cycle(service, at: 1300)
        #expect(fake.updates.count == 1)
        #expect(fake.updates.first?.confirm == false)
        #expect(fake.updates.first?.trusted == "h1")
        cycle(service, at: 1600) // job still running: no second update
        #expect(fake.updates.count == 1)
    }

    @Test func temporaryCheckoutSuppressesUpdatesEvenWhenAnotherSourceIsBehind() throws {
        let fake = Fake()
        fake.state = "update_available"
        fake.temporaryCheckout = true
        fake.settings.autoApply = true
        let service = watcher(fake)

        cycle(service, at: 1000)
        #expect(fake.count("fetch") == 1)
        #expect(fake.updates.isEmpty)

        try service.withWorktreeMutation(fake.stack) {
            fake.lock.withLock { fake.temporaryCheckout = false }
            cycle(service, at: 1300)
            #expect(fake.count("fetch") == 1)
        }
        cycle(service, at: 1300)
        #expect(fake.count("fetch") == 2)
        #expect(fake.updates.count == 1)
    }

    @Test func gatedUpdateStaysPendingAndBlocksAutoApplyUntilApplied() {
        let fake = Fake()
        fake.state = "update_available"
        fake.settings.autoApply = true
        let service = watcher(fake)
        cycle(service, at: 1000)
        #expect(fake.updates.count == 1)

        fake.lock.withLock {
            fake.job = .succeeded(.object([
                "result": .string("awaiting_confirmation"), "reason": .string("plan has 1 breaking action(s)"),
                "breaking": .array([.object(["name": .string("web")])]),
            ]))
        }
        cycle(service, at: 1300)
        let pending = fake.lock.withLock { fake.settings.pending }
        #expect(pending?.objectFields?["result"] == .string("awaiting_confirmation"))
        #expect(fake.events.contains("stack.sources.update_finished"))
        #expect(fake.updates.count == 1) // pending blocks a second auto update

        _ = try? service.startUpdate(fake.stack, confirm: true)
        #expect(fake.updates.last?.confirm == true)
        fake.lock.withLock { fake.job = .succeeded(.object(["result": .string("applied")])) }
        cycle(service, at: 1310)
        #expect(fake.lock.withLock { fake.settings.pending } == nil)
    }

    @Test func failedUpdateIsRecordedAsPending() {
        let fake = Fake()
        fake.state = "update_available"
        fake.settings.autoApply = true
        let service = watcher(fake)
        cycle(service, at: 1000)
        fake.lock.withLock { fake.job = .failed("hook postApply of self failed (exit 2)") }
        cycle(service, at: 1010)
        let pending = fake.lock.withLock { fake.settings.pending }
        #expect(pending?.objectFields?["result"] == .string("failed"))
        #expect(pending?.objectFields?["reason"] == .string("hook postApply of self failed (exit 2)"))
    }

    @Test func snapshotCombinesSettingsAndLastStatus() {
        let fake = Fake()
        fake.settings.autoApply = true
        let service = watcher(fake)
        cycle(service, at: 1000)
        let snapshot = service.snapshot(fake.stack).objectFields ?? [:]
        #expect(snapshot["autoApply"] == .bool(true))
        #expect(snapshot["pollSeconds"] == .number(300))
        if case let .array(sources)? = snapshot["sources"] { #expect(sources.count == 1) } else { Issue.record("no sources") }
    }

    @Test func snapshotRecordsAFinishedUpdateOnce() {
        let fake = Fake()
        fake.state = "update_available"
        fake.settings.autoApply = true
        let service = watcher(fake)
        cycle(service, at: 1000)
        fake.lock.withLock { fake.job = .failed("apply failed") }
        let snapshot = service.snapshot(fake.stack).objectFields ?? [:]
        #expect(snapshot["pending"]?.objectFields?["result"] == .string("failed"))
        #expect(snapshot["updateJobId"] == nil || snapshot["updateJobId"] == .null)
        _ = service.snapshot(fake.stack)
        let finished = fake.lock.withLock { fake.events.filter { $0 == "stack.sources.update_finished" }.count }
        #expect(finished == 1)
    }
}
