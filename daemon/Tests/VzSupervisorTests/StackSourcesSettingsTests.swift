import Foundation
import Testing
import VzDaemonKit
@testable import VzSupervisor

struct StackSourcesSettingsTests {
    @Test func settingsRoundTripAndDefaultWhenMissing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vzsrc-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let database = try StateDatabase(path: dir.appendingPathComponent("state.sqlite").path)

        #expect(try database.stackSourcesSettings(stackID: "s1") == StackSourcesSettings())
        let pending: JSONValue = .object(["result": .string("awaiting_confirmation")])
        let job = StackSourcesUpdateJob(id: "job-1", startedAt: Date(timeIntervalSince1970: 1_765_000_000))
        let saved = StackSourcesSettings(
            autoApply: true, pausedUntil: .distantFuture, trustedHooksHash: "abc", pending: pending, updateJob: job
        )
        try database.saveStackSourcesSettings(saved, stackID: "s1")
        let loaded = try database.stackSourcesSettings(stackID: "s1")
        #expect(loaded.autoApply)
        #expect(loaded.trustedHooksHash == "abc")
        #expect(loaded.pending == pending)
        #expect(loaded.updateJob == job)
        #expect(loaded.isPaused(at: Date()))

        try database.deleteStackSourcesSettings(stackID: "s1")
        #expect(try database.stackSourcesSettings(stackID: "s1") == StackSourcesSettings())
    }

    @Test func pauseEndsAtItsDate() {
        let settings = StackSourcesSettings(pausedUntil: Date(timeIntervalSince1970: 100))
        #expect(settings.isPaused(at: Date(timeIntervalSince1970: 99)))
        #expect(!settings.isPaused(at: Date(timeIntervalSince1970: 100)))
        #expect(!StackSourcesSettings().isPaused(at: Date()))
    }
}
