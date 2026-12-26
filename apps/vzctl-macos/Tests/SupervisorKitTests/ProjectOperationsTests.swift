import Foundation
import Synchronization
import Testing
@testable import SupervisorKit

private let project = SupervisorProject(id: "scope/demo", path: "/lab/demo", name: "demo")
private let base = "/v1/stacks/scope%2Fdemo"
private let journal = #"{"id":"journal-23","status":"failed","step":"ensure_nets","mode":"up","error":"worker interrupted"}"#

private func bundle(journal: String = "null", lease: String = "null") -> String {
    #"{"sections":{"apply":{"ok":true,"data":{"journal":"# + journal + #","lease":"# + lease + "}}}}"
}

@MainActor private func until(_ check: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !check() {
        try #require(ContinuousClock.now < deadline, "Operation timed out")
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor @Test func sameProjectReopensAcceptedJobAfterLostReadsAndNavigation() async throws {
    let returning = Mutex(false)
    let fixture = try WireFixture { req, occurrence in
        switch req.path {
        case base + "/status": return .http(200, bundle())
        case base + "/apply": return .http(202, #"{"jobId":"active/1"}"#)
        case "/v1/jobs/active%2F1":
            if occurrence == 1 { return .http(200, #"{"jobId":"active/1","status":"running","progress":{"percent":30},"log":["phase 1"]}"#) }
            if !returning.withLock({ $0 }) { return .http(503, "{}") }
            return .http(200, #"{"jobId":"active/1","status":"succeeded","progress":{"percent":100},"log":["phase 1","phase 2"]}"#)
        default: return .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let store = ProjectOperationStore()
    let operations = store.operations(for: project, client: client)
    await operations.refreshStatus()
    operations.submit(.apply, journalID: nil)
    operations.submit(.apply, journalID: nil)
    try await until { operations.job?.progress?.percent == 30 }
    let other = SupervisorProject(id: "other", path: "/lab/other", name: "demo")
    #expect(store.operations(for: other, client: client).jobID == nil)
    try await until { operations.operationError?.text(.deDE).contains("unterbrochen") == true }
    let reopened = store.operations(for: project, client: client)
    #expect(reopened === operations && reopened.jobID == "active/1" && reopened.job?.log == ["phase 1"])
    returning.withLock { $0 = true }
    try await until { !reopened.busy }
    #expect(reopened.job?.log == ["phase 1", "phase 2"] && reopened.job?.status == .succeeded)
    #expect(fixture.requests.filter { $0.method == "POST" }.map(\.path) == [base + "/apply"])
}

@MainActor @Test(arguments: [false, true])
func ambiguousStartAndLostJobKeepRecoveryReadOnly(lostJob: Bool) async throws {
    let fixture = try WireFixture { req, _ in
        if req.path == base + "/status" { return .http(200, bundle()) }
        if req.method == "POST" { return lostJob ? .http(202, #"{"jobId":"gone"}"#) : .close }
        return .http(404, "{}")
    }
    defer { fixture.close() }
    let operations = ProjectOperations(project: project, client: SupervisorClient(endpoint: try .resolve(environment: fixture.environment)))
    await operations.refreshStatus()
    operations.submit(.down, journalID: nil)
    try await until { !operations.busy }
    await operations.refreshStatus()
    #expect(operations.jobID == (lostJob ? "gone" : nil))
    #expect(operations.operationError?.text(.deDE).contains(lostJob ? "nicht mehr vorhanden" : "unbestätigt") == true)
    #expect(operations.operationError?.text(.enUS).contains(lostJob ? "no longer has" : "not confirmed") == true)
    #expect(fixture.requests.filter { $0.method == "POST" }.count == 1)
}

@MainActor @Test func recoveryRequiresCurrentJournalAndLeaseAndPreservesBackendError() async throws {
    let snapshot = Mutex(bundle(journal: journal, lease: #"{"holder":"lab:42","expires_at":"2099-01-01T00:00:00Z"}"#))
    let fixture = try WireFixture { req, _ in
        if req.path == base + "/status" { return .http(200, snapshot.withLock { $0 }) }
        if req.method == "POST" { return .http(202, #"{"jobId":"recovery"}"#) }
        return .http(200, #"{"jobId":"recovery","status":"failed","error":"desired config changed; run --abort"}"#)
    }
    defer { fixture.close() }
    let operations = ProjectOperations(project: project, client: SupervisorClient(endpoint: try .resolve(environment: fixture.environment)))
    await operations.refreshStatus()
    #expect(operations.status?.recovery?.journal?.error == "worker interrupted")
    for action: StackOperation in [.apply, .abort, .resume] {
        #expect(!operations.allows(action))
        operations.submit(action, journalID: "journal-23")
    }
    for lease in [#"{"holder":"bad","expires_at":"?"}"#, #"{}"#] {
        snapshot.withLock { $0 = bundle(journal: journal, lease: lease) }
        await operations.refreshStatus()
        #expect(!operations.allows(.abort))
    }
    snapshot.withLock { $0 = bundle(journal: journal, lease: #"{"holder":"lab:42","expires_at":"2020-01-01T00:00:00Z"}"#) }
    await operations.refreshStatus()
    #expect(operations.allows(.resume) && operations.allows(.abort) && !operations.allows(.up))
    operations.submit(.abort, journalID: "stale")
    // Lease changed while the confirmation sheet was open.
    snapshot.withLock { $0 = bundle(journal: journal, lease: #"{"holder":"other:1","expires_at":"2099-01-01T00:00:00Z"}"#) }
    operations.submit(.abort, journalID: "journal-23")
    try await until { !operations.busy }
    #expect(fixture.requests.allSatisfy { $0.method == "GET" })
    snapshot.withLock { $0 = bundle(journal: journal) }
    await operations.refreshStatus()
    operations.submit(.resume, journalID: "journal-23")
    try await until { !operations.busy }
    #expect(!operations.allows(.resume) && operations.allows(.abort))
    #expect(operations.operationError?.text(.deDE).contains("desired config changed") == true)
    operations.submit(.abort, journalID: "journal-23")
    try await until { !operations.busy }
    let posts = fixture.requests.filter { $0.method == "POST" }
    #expect(posts.map(\.path) == [base + "/recover", base + "/recover"])
    let bodies = posts.map { String(decoding: $0.body, as: UTF8.self) }
    #expect(bodies == [#"{"journalId":"journal-23","resume":true}"#, #"{"abort":true,"journalId":"journal-23"}"#])
}

@MainActor @Test func failedCancelStaysVisibleWhileTheJobRuns() async throws {
    let finished = Mutex(false)
    let fixture = try WireFixture { req, _ in
        switch (req.method, req.path) {
        case ("GET", base + "/status"): .http(200, bundle())
        case ("POST", base + "/apply"): .http(202, #"{"jobId":"slow"}"#)
        case ("POST", "/v1/jobs/slow/cancel"): .http(500, "{}")
        default: .http(200, #"{"jobId":"slow","status":"\#(finished.withLock { $0 } ? "succeeded" : "running")"}"#)
        }
    }
    defer { fixture.close() }
    let operations = ProjectOperations(project: project, client: SupervisorClient(endpoint: try .resolve(environment: fixture.environment)),
                                       pollInterval: .milliseconds(20))
    await operations.refreshStatus()
    operations.submit(.apply, journalID: nil)
    try await until { operations.job != nil }
    operations.cancelJob()
    try await until { !operations.cancelling }
    let reads = fixture.requests.count
    try await until { fixture.requests.count > reads + 3 }
    #expect(operations.cancelError != nil && operations.operationError == nil && operations.busy)
    finished.withLock { $0 = true }
    try await until { !operations.busy }
    #expect(operations.cancelError == nil && operations.job?.status == .succeeded)
}

@Test func nativeStackRoutesUseOnlyDocumentedOptions() async throws {
    let fixture = try WireFixture { req, _ in
        req.method == "GET"
            ? .http(200, #"{"actions":[{"action":"delete","kind":"vm","name":"old","breaking":true,"reason":"absent"}]}"#)
            : .http(202, #"{"jobId":"id"}"#)
    }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    #expect(try await client.stackPlan(project.id).actions.first?.breaking == true)
    for action: StackOperation in [.up, .apply, .down] {
        _ = try await client.startStackOperation(action, projectID: project.id, force: action == .apply)
    }
    await #expect(throws: SupervisorProtocolError.self) {
        try await client.startStackOperation(.purge, projectID: project.id)
    }
    #expect(fixture.requests.map(\.path) == ["diff", "up", "apply", "down"].map { base + "/" + $0 })
    #expect(try fixture.requests.dropFirst().map {
        try JSONDecoder().decode([String: Bool].self, from: $0.body)
    } == [[:], ["force": true], [:]])
}

@Test func creationClaimsNewFolderAndPreservesExistingYAML() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = try ProjectScaffold.create(in: root, name: "123")
    let config = folder.appendingPathComponent("hypernetwork.config.yaml")
    let yaml = try String(contentsOf: config, encoding: .utf8)
    #expect(yaml.contains("project: \"123\"") && yaml.contains("vms: {}"))
    try Data("keep".utf8).write(to: config)
    #expect(throws: (any Error).self) { try ProjectScaffold.create(in: root, name: "123") }
    #expect(try String(contentsOf: config, encoding: .utf8) == "keep")
    for name in ["../bad", "bad\n", "-a", "", "default"] { #expect(!ProjectScaffold.accepts(name: name)) }
    #expect(throws: NativeMessage.self) { try ProjectScaffold.create(in: root, name: "default") }
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("default").path))
}

@MainActor @Test func unavailableJournalKeepsRecoveryClosedAndGracefulDownAvailable() async throws {
    let fixture = try WireFixture { _, _ in
        .http(200, #"{"sections":{"apply":{"ok":false,"data":null},"health":{"ok":false,"data":{"summary":{"message":"VM inventory unavailable"}}}}}"#)
    }
    defer { fixture.close() }
    let operations = ProjectOperations(project: project, client: SupervisorClient(endpoint: try .resolve(environment: fixture.environment)))
    await operations.refreshStatus()
    #expect(operations.status?.health?.summary.message == "VM inventory unavailable")
    #expect(operations.status?.recovery == nil)
    #expect(!operations.allows(.resume) && !operations.allows(.abort) && operations.allows(.down))
    #expect(fixture.requests.map(\.method) == ["GET"])
}

@MainActor
@Test func newProjectWindowObservesAnotherClientsJobWithoutSubmitting() async throws {
    let other = SupervisorProject(id: "second", path: "/other/demo", name: project.name)
    let released = Mutex(false)
    let live = #"{"jobId":"existing/id","projectId":"scope/demo","projectPath":"/lab/demo","operation":"down","status":"running"}"#
    let fixture = try WireFixture { request, _ in
        if request.path.hasSuffix("/status") {
            let value = released.withLock { $0 } ? "null" : live
            return .http(200, #"{"activeJob":"# + value + #","sections":{"apply":{"ok":true,"data":{"journal":null,"lease":null}}}}"#)
        }
        if request.path == "/v1/jobs/existing%2Fid" {
            let state = released.withLock { $0 } ? "succeeded" : "running"
            return .http(200, #"{"jobId":"existing/id","kind":"stack.down","status":""# + state + #"","log":["observed"]}"#)
        }
        return .http(405, "{}")
    }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let unrelated = ProjectOperations(project: other, client: client)
    await unrelated.refreshStatus()
    #expect(unrelated.jobID == nil && !unrelated.busy)
    let observing = ProjectOperations(project: project, client: client, pollInterval: .milliseconds(5))
    await observing.refreshStatus()
    #expect(observing.jobID == "existing/id" && observing.busy && observing.operation == .down)
    observing.submit(.apply, journalID: nil)
    try await until { observing.job?.log == ["observed"] }
    released.withLock { $0 = true }
    try await until { !observing.busy }
    #expect(observing.job?.status == .succeeded)
    #expect(fixture.requests.allSatisfy { $0.method == "GET" })
}
