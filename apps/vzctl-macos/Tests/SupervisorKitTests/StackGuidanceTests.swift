import Foundation
import Synchronization
import Testing
@testable import SupervisorKit

private func status(phase: String, vms: [(String, String)] = [("web", "stopped")], journal: String = "null",
                    lease: String = "null", health: String = "ok") throws -> StackStatus {
    let items = vms.map { #"{"id":"\#($0.0)","name":"\#($0.0)","state":"\#($0.1)"}"# }.joined(separator: ",")
    let json = #"{"sections":{"stack":{"ok":true,"data":{"project":"demo","phase":"\#(phase)","items":[\#(items)]}},"#
        + #""health":{"ok":true,"data":{"summary":{"health":"\#(health)"}}},"#
        + #""apply":{"ok":true,"data":{"journal":\#(journal),"lease":\#(lease)}}}}"#
    return try JSONDecoder().decode(StackStatus.self, from: Data(json.utf8))
}

private func plan(_ breaking: [Bool]) throws -> StackPlan {
    let actions = breaking.map { #"{"action":"create","kind":"vm","name":"web","reason":"missing","breaking":\#($0)}"# }
    return try JSONDecoder().decode(StackPlan.self, from: Data(#"{"actions":[\#(actions.joined(separator: ","))]}"#.utf8))
}

private func next(_ status: StackStatus?, current: Bool = true, busy: Bool = false, plan: StackPlan? = nil) -> StackNextStep {
    .next(status: status, current: current, busy: busy, plan: plan)
}

@Test func nextStepFollowsTheStack() throws {
    #expect(next(nil) == .loading)
    #expect(next(try status(phase: "running"), current: false) == .unavailable)
    #expect(next(try status(phase: "running"), busy: true) == .working)
    // A stopped project is normal. It offers Up instead of a warning.
    #expect(next(try status(phase: "down")) == .start)
    #expect(next(try status(phase: "down", vms: [])) == .declare)
    #expect(next(try status(phase: "partial", vms: [("a", "running"), ("b", "stopped")])) == .startMissing(running: 1, total: 2))
    #expect(next(try status(phase: "failed")) == .inspect)
    #expect(next(try status(phase: "running", health: "critical")) == .inspect)
    #expect(next(try status(phase: "running")) == .review)
    #expect(next(try status(phase: "running"), plan: try plan([])) == .upToDate)
    #expect(next(try status(phase: "running"), plan: try plan([false, true])) == .apply(changes: 2, breaking: true))
    let journal = #"{"id":"j","status":"failed","step":"ensure_nets"}"#
    #expect(next(try status(phase: "running", journal: journal), plan: try plan([])) == .recover(resumable: true))
    let held = #"{"holder":"cli:1","expires_at":"2099-01-01T00:00:00Z"}"#
    #expect(next(try status(phase: "running", journal: journal, lease: held)) == .locked(step: "ensure_nets"))
}

@Test func statusPublishesRuntimeIDs() throws {
    let snapshot = try status(phase: "partial", vms: [("web", "running"), ("demo/db", "stopped")])
    #expect(snapshot.runtimeVMs.map(\.id) == ["demo/web", "demo/db"])
    #expect(snapshot.runningVMCount == 1)
}

@MainActor private func until(_ check: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !check() {
        try #require(ContinuousClock.now < deadline, "Timed out")
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor @Test func hostMonitorReportsTonesAndLosesNothingOffline() async throws {
    let offline = Mutex(false)
    func bundle(_ phase: String) -> String {
        #"{"sections":{"stack":{"ok":true,"data":{"project":"p","phase":"\#(phase)","items":[]}},"apply":{"ok":true,"data":{"journal":null,"lease":null}}}}"#
    }
    let up = bundle("running"), down = bundle("down")
    let fixture = try WireFixture { req, _ in
        if offline.withLock({ $0 }) { return .http(503, "{}") }
        switch req.path {
        case "/v1/stacks": return .http(200, #"{"stacks":[{"id":"a","path":"/a","name":"a"},{"id":"b","path":"/b","name":"b"}]}"#)
        case "/v1/stacks/a/status": return .http(200, up)
        case "/v1/stacks/b/status": return .http(200, down)
        default: return .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let monitor = HostMonitor(client: client, operations: ProjectOperationStore())
    await monitor.refresh()
    #expect(monitor.state == .ready)
    #expect(monitor.projects.map { monitor.operations(for: $0).tone } == [.running, .stopped])
    offline.withLock { $0 = true }
    await monitor.refresh()
    guard case .offline = monitor.state else { Issue.record("Expected offline"); return }
    #expect(monitor.projects.count == 2)
}

@MainActor @Test func hostMonitorReadsOnlyWhileSomeoneWatches() async throws {
    let fixture = try WireFixture { req, _ in
        req.path == "/v1/stacks" ? .http(200, #"{"stacks":[]}"#) : .http(404, "{}")
    }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let monitor = HostMonitor(client: client, operations: ProjectOperationStore(), interval: .milliseconds(20))
    func reads() -> Int { fixture.requests.filter { $0.path == "/v1/stacks" }.count }
    #expect(reads() == 0)
    let window = Task { await monitor.watch() }
    try await until { reads() > 1 }
    window.cancel()
    await window.value
    try await Task.sleep(for: .milliseconds(100))
    let stopped = reads()
    try await Task.sleep(for: .milliseconds(150))
    #expect(reads() == stopped)
    monitor.background = true
    try await until { reads() > stopped }
    monitor.background = false
}

@MainActor @Test func cancellingAJobKeepsFollowingItsOutcome() async throws {
    let cancelled = Mutex(false)
    let bundle = #"{"sections":{"apply":{"ok":true,"data":{"journal":null,"lease":null}}}}"#
    let fixture = try WireFixture { req, _ in
        switch req.path {
        case "/v1/stacks/demo/status": return .http(200, bundle)
        case "/v1/stacks/demo/up": return .http(202, #"{"jobId":"job"}"#)
        case "/v1/jobs/job/cancel":
            cancelled.withLock { $0 = true }
            return .http(202, #"{"jobId":"job"}"#)
        case "/v1/jobs/job":
            return .http(200, cancelled.withLock { $0 } ? #"{"jobId":"job","status":"failed","error":"cancelled"}"#
                                                        : #"{"jobId":"job","status":"running"}"#)
        default: return .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let store = ProjectOperationStore()
    var finished: [String] = []
    store.onFinish = { finished.append($0.project.id) }
    let operations = store.operations(for: SupervisorProject(id: "demo", path: "/demo", name: "demo"), client: client)
    await operations.refreshStatus()
    operations.cancelJob()
    operations.submit(.up, journalID: nil)
    try await until { operations.job?.status == .running }
    operations.cancelJob()
    operations.cancelJob()
    try await until { !operations.busy }
    #expect(operations.operationError?.text(.deDE) == "cancelled" && !operations.cancelling)
    #expect(fixture.requests.filter { $0.path.hasSuffix("/cancel") }.count == 1)
    #expect(finished == ["demo"])
}
