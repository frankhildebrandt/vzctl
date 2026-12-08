import Foundation
import Testing
import VzDaemonKit
@testable import VzSupervisor

struct DefaultDockerControllerTests {
    /// Fake runs: returns `next` (a `maintain` payload) or blocks while `hold` is set.
    final class Fake: @unchecked Sendable {
        let lock = NSLock()
        var runs = 0
        var events: [JSONValue] = []
        var next: JSONValue = Fake.payload(skipped: "stopped")
        var hold = false
        var stamp: Date? = Date(timeIntervalSince1970: 1)

        var runCount: Int { lock.withLock { runs } }
        var eventCount: Int { lock.withLock { events.count } }

        func run() -> JSONValue {
            lock.withLock { runs += 1 }
            while lock.withLock({ hold }) { Thread.sleep(forTimeInterval: 0.005) }
            return lock.withLock { next }
        }

        static func payload(skipped: String? = nil, actions: [String] = [], kept: String? = nil) -> JSONValue {
            .object([
                "skipped": skipped.map(JSONValue.string) ?? .null,
                "actions": .array(actions.map(JSONValue.string)),
                "keptBecause": kept.map(JSONValue.string) ?? .null,
                "at": .string(UUID().uuidString),
            ])
        }
    }

    private func controller(_ fake: Fake, root: URL, interval: TimeInterval = 60) -> DefaultDockerController {
        DefaultDockerController(
            stateDirectory: root, interval: interval,
            worker: { _ in fake.run() },
            settingsStamp: { fake.lock.withLock { fake.stamp } },
            event: { _, data in fake.lock.withLock { fake.events.append(.object(data)) } }
        )
    }

    @Test func theTimerRunsMaintenanceEveryInterval() throws {
        try withDirectory { root in
            let fake = Fake()
            let service = controller(fake, root: root, interval: 0.02)
            service.start()
            try awaitCondition { fake.runCount >= 3 }
            service.stop()
            let stoppedAt = fake.runCount
            Thread.sleep(forTimeInterval: 0.1)
            #expect(fake.runCount == stoppedAt)
        }
    }

    @Test func aRunningMaintenanceIsNeverStartedTwice() throws {
        try withDirectory { root in
            let fake = Fake()
            fake.hold = true
            let service = controller(fake, root: root)
            service.tick()
            try awaitCondition { fake.runCount == 1 }
            for _ in 0..<20 { service.tick() }
            #expect(fake.runCount == 1)
            fake.lock.withLock { fake.hold = false }
            try awaitCondition { fake.eventCount == 1 }
            service.tick()
            try awaitCondition { fake.runCount == 2 }
        }
    }

    @Test func aDisabledVMIsNotAskedAgainUntilItsSettingsChange() throws {
        try withDirectory { root in
            let fake = Fake()
            fake.next = Fake.payload(skipped: "disabled")
            let service = controller(fake, root: root)
            service.tick()
            try awaitCondition { fake.eventCount == 1 }
            for _ in 0..<5 { service.tick() }
            Thread.sleep(forTimeInterval: 0.05)
            #expect(fake.runCount == 1)
            fake.lock.withLock { fake.stamp = Date(timeIntervalSince1970: 2) }
            service.tick()
            try awaitCondition { fake.runCount == 2 }
        }
    }

    @Test func eventsOnlyForChangedOutcomesAndTheStatusIsPrivate() throws {
        try withDirectory { root in
            let fake = Fake()
            fake.next = Fake.payload(actions: [], kept: "used recently")
            let service = controller(fake, root: root)
            for expected in [1, 2] {
                service.tick()
                try awaitCondition { fake.runCount == expected }
                Thread.sleep(forTimeInterval: 0.02)
            }
            #expect(fake.eventCount == 1, "a new `at` alone is no change")
            fake.lock.withLock { fake.next = Fake.payload(actions: ["stop"]) }
            service.tick()
            try awaitCondition { fake.eventCount == 2 }
            let status = fake.lock.withLock { fake.events.last }
            guard case let .object(data)? = status, case let .object(last)? = data["status"] else {
                Issue.record("event without status")
                return
            }
            #expect(last["state"] == .string("stopped"))
            let file = root.appendingPathComponent(DefaultDockerController.statusFile).path
            let attributes = try FileManager.default.attributesOfItem(atPath: file)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            let restored = controller(fake, root: root)
            restored.tick()
            try awaitCondition { fake.runCount == 4 }
            Thread.sleep(forTimeInterval: 0.02)
            #expect(fake.eventCount == 2, "a restart remembers the last outcome")
        }
    }

    @Test func publicStatusNamesTheStateAfterTheRun() {
        func state(_ payload: JSONValue) -> JSONValue? {
            guard case let .object(status) = DefaultDockerController.publicStatus(payload) else { return nil }
            return status["state"]
        }
        #expect(state(Fake.payload(actions: ["prune", "trim"])) == .string("running"))
        #expect(state(Fake.payload(actions: ["stop"])) == .string("stopped"))
        #expect(state(Fake.payload(skipped: "missing")) == .string("missing"))
        #expect(state(.string("garbage")) == .string("Degraded"))
    }

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vzdd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func awaitCondition(_ ready: () -> Bool) throws {
        let until = Date().addingTimeInterval(3)
        while !ready() && Date() < until { Thread.sleep(forTimeInterval: 0.005) }
        #expect(ready())
    }
}
