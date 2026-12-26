import Foundation
import Testing
import VzDaemonKit
@testable import VzSupervisor

@Test func edgeDesiredStateIsProjectScopedAndGenerationIsMonotonic() throws {
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("vzctl-edge-db-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: path) }
    let database = try StateDatabase(path: path.path)
    try database.setEdgeHostServices(
        project: "alpha", hosts: .array([.string("web.svc.alpha.vz.test")])
    )
    try database.setEdgeIngress(
        project: "alpha", value: .object(["project": .string("alpha")])
    )
    try database.setEdgeDNSRecords(
        project: "alpha",
        records: .array([.object([
            "name": .string("api"),
            "network": .string("containers"),
            "ip": .string("10.95.0.10"),
        ])])
    )
    try database.setEdgeOIDC(
        project: "beta", value: .object(["project": .string("beta")])
    )
    let records = try database.edgeProjects()
    #expect(records.map(\.project) == ["alpha", "beta"])
    #expect(records[0].ingress != nil)
    #expect(records[0].dnsRecords != .array([]))
    #expect(records[0].oidc == nil)
    #expect(records[1].ingress == nil)
    #expect(records[1].dnsRecords == .array([]))
    #expect(records[1].oidc != nil)
    #expect(try database.nextEdgeGeneration() == 1)
    #expect(try database.nextEdgeGeneration() == 2)
}

@Test func networkResiliencePolicyIsPersistedAndRemovedByProject() throws {
    let database = try temporaryDatabase()
    try database.setNetworkResiliencePolicy(
        project: "edge-dmz",
        stack: "edge-dmz",
        probeEnabled: true,
        probeURL: "https://captive.apple.com/",
        restartVMs: false
    )
    var records = try database.networkResiliencePolicies()
    #expect(records.count == 1)
    #expect(records[0].project == "edge-dmz")
    #expect(records[0].probeEnabled)
    #expect(!records[0].restartVMs)

    try database.removeNetworkResiliencePolicy(project: "edge-dmz")
    records = try database.networkResiliencePolicies()
    #expect(records.isEmpty)
}

@Test func applyJournalBlocksParallelHolderAndSupportsAbort() throws {
    let database = try temporaryDatabase()
    let holder = "test:\(ProcessInfo.processInfo.processIdentifier)"
    let journal = try database.beginApply(
        stackID: "project:stack",
        holder: holder,
        desiredHash: "abc",
        payload: #"{"desired_hash":"abc"}"#,
        resume: false
    )

    #expect(journal.generation == 1)
    #expect(journal.step == "validate")
    #expect(throws: ReconcileDatabaseError.self) {
        _ = try database.beginApply(
            stackID: "project:stack",
            holder: "other:\(ProcessInfo.processInfo.processIdentifier)",
            desiredHash: "abc",
            payload: #"{"desired_hash":"abc"}"#,
            resume: false
        )
    }

    let aborted = try database.abortApply(stackID: "project:stack", holder: holder)
    #expect(aborted.status == "aborted")
    #expect(try database.stackState(stackID: "project:stack").journal == nil)
    #expect(try database.stackState(stackID: "project:stack").lease == nil)
}

@Test func failedJournalResumesSameGenerationAfterDeadHolder() throws {
    let database = try temporaryDatabase()
    let original = try database.beginApply(
        stackID: "project:stack",
        holder: "dead:2147483646",
        desiredHash: "abc",
        payload: #"{"desired_hash":"abc"}"#,
        resume: false
    )
    _ = try database.advanceApply(
        id: original.id,
        stackID: "project:stack",
        holder: "dead:2147483646",
        step: "ensure_nets",
        status: "failed",
        error: "crash"
    )

    let resumed = try database.beginApply(
        stackID: "project:stack",
        holder: "resume:\(ProcessInfo.processInfo.processIdentifier)",
        desiredHash: "abc",
        payload: #"{"desired_hash":"abc"}"#,
        resume: true
    )
    #expect(resumed.id == original.id)
    #expect(resumed.generation == original.generation)
    #expect(resumed.step == "ensure_nets")
    #expect(resumed.status == "running")
}

@Test func resumeCannotReopenAnAbortedJournalOrClaimItsReplacement() throws {
    let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: state) }
    let server = try SupervisorServer(stateDirectory: state)
    defer { server.stop() }
    let stackID = "project:stack"
    let holder = "test:\(ProcessInfo.processInfo.processIdentifier)"
    var params: [String: JSONValue] = [
        "stack_id": .string(stackID), "holder": .string(holder),
        "mode": .string("resume"), "desired_hash": .string("abc"),
    ]
    func resume() -> JSONRPCResponse {
        let method = params["expected_journal_id"] == nil ? "stack.begin" : "stack.journal.resume"
        return server.dispatchRPC(method: method, params: .object(params))
    }
    #expect(server.dispatchRPC(method: "stack.journal.resume", params: .object(params)).error?.code == -32602)

    let original = try server.database.beginApply(stackID: stackID, holder: holder, desiredHash: "abc",
        payload: #"{"desired_hash":"abc","mode":"down","purge":true}"#, resume: false)
    _ = try server.database.abortApply(stackID: stackID, holder: holder)
    // Older clients omit the ID. Even then a resume must never create a journal.
    #expect(resume().error?.code == 5)
    params["expected_journal_id"] = .string(original.id)
    #expect(resume().error?.code == 5)
    let empty = try server.database.stackState(stackID: stackID)
    #expect(empty.journal == nil)
    #expect(empty.lease == nil)

    // Same desired hash, different operation. A stale resume must not clear its failure.
    let replacement = try server.database.beginApply(stackID: stackID, holder: holder, desiredHash: "abc",
        payload: #"{"desired_hash":"abc","mode":"apply"}"#, resume: false)
    _ = try server.database.advanceApply(id: replacement.id, stackID: stackID, holder: holder,
        step: "ensure_images", status: "failed", error: "interrupted")
    let before = try server.database.stackState(stackID: stackID).json
    #expect(resume().error?.code == 5)
    params["holder"] = .string("other:\(ProcessInfo.processInfo.processIdentifier)")
    #expect(resume().error?.code == 5)
    params["expected_journal_id"] = .number(42)
    #expect(resume().error?.code == -32602)
    params["expected_journal_id"] = .string(replacement.id)
    #expect(resume().error?.code == 6)
    #expect(try server.database.stackState(stackID: stackID).json == before)

    params["holder"] = .string(holder)
    let resumed = resume()
    #expect(resumed.result?.objectFields?["id"] == .string(replacement.id))
    #expect(resumed.result?.objectFields?["status"] == .string("running"))
    params.removeValue(forKey: "expected_journal_id")
    #expect(resume().result?.objectFields?["id"] == .string(replacement.id))
}

@Test func abortChecksExpectedJournalBeforeChangingState() throws {
    let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: state) }
    let server = try SupervisorServer(stateDirectory: state)
    defer { server.stop() }
    let stackID = "project:stack"
    let holder = "test:\(ProcessInfo.processInfo.processIdentifier)"
    func begin() throws -> String {
        try server.database.beginApply(stackID: stackID, holder: holder, desiredHash: "abc",
            payload: #"{"desired_hash":"abc","mode":"apply"}"#, resume: false).id
    }
    func abort(_ expected: JSONValue?, as owner: String) -> JSONRPCResponse {
        var params: [String: JSONValue] = [
            "stack_id": .string(stackID), "holder": .string(owner), "reason": .string("superseded"),
        ]
        params["expected_journal_id"] = expected
        return server.dispatchRPC(method: expected == nil ? "stack.abort" : "stack.journal.abort", params: .object(params))
    }
    let first = try begin()
    let missingID: JSONValue = .object(["stack_id": .string(stackID), "holder": .string(holder)])
    #expect(server.dispatchRPC(method: "stack.journal.abort", params: missingID).error?.code == -32602)
    #expect(abort(nil, as: holder).result?.objectFields?["id"] == .string(first))
    #expect(abort(.string(first), as: holder).error?.code == 5)
    let second = try begin()
    let before = try server.database.stackState(stackID: stackID).json
    for invalid: JSONValue in [.null, .number(42), .string(""), .string("  ")] {
        #expect(abort(invalid, as: holder).error?.code == -32602)
    }
    let other = "other:\(ProcessInfo.processInfo.processIdentifier)"
    #expect(abort(.string(first), as: holder).error?.code == 5)
    #expect(abort(.string(first), as: other).error?.code == 5)
    #expect(abort(.string(second), as: other).error?.code == 6)
    #expect(try server.database.stackState(stackID: stackID).json == before)
    let result = abort(.string(second), as: holder).result?.objectFields
    #expect(result?["id"] == .string(second))
    #expect(result?["status"] == .string("aborted"))
    #expect(result?["error"] == .string("superseded"))
    #expect(try server.database.stackState(stackID: stackID).lease == nil)
}

@Test func finishCommitsActualResourcesAndMakesNextApplyIdempotent() throws {
    let database = try temporaryDatabase()
    let holder = "test:\(ProcessInfo.processInfo.processIdentifier)"
    let journal = try database.beginApply(
        stackID: "project:stack",
        holder: holder,
        desiredHash: "abc",
        payload: #"{"desired_hash":"abc"}"#,
        resume: false
    )
    let resources = [
        StackResourceRecord(
            kind: "network",
            name: "lan",
            labels: ["managed-by": "vzctl", "spec": #"{"cidr":"10.0.0.0/24"}"#],
            state: "active"
        ),
    ]
    let encoded = String(decoding: try JSONEncoder().encode(resources), as: UTF8.self)
    try database.finishApply(
        id: journal.id,
        stackID: "project:stack",
        holder: holder,
        resourcesJSON: encoded
    )

    let state = try database.stackState(stackID: "project:stack")
    #expect(state.journal == nil)
    #expect(state.lease == nil)
    #expect(state.resources.count == 1)
    #expect(state.resources[0].name == "lan")
}

private func temporaryDatabase() throws -> StateDatabase {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return try StateDatabase(path: directory.appendingPathComponent("state.sqlite").path)
}

@Test func heartbeatKeepsLongStepOwnedWithoutMovingCheckpoint() throws {
    var now = Date(timeIntervalSince1970: 1_000)
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: path) }
    let database = try StateDatabase(path: path, leaseDuration: 10, leaseNow: { now })
    let holder = "test:\(ProcessInfo.processInfo.processIdentifier)"
    let journal = try database.beginApply(stackID: "p:s", holder: holder, desiredHash: "a",
                                          payload: #"{"desired_hash":"a"}"#, resume: false)
    for _ in 0..<20 {
        now.addTimeInterval(5)
        try database.heartbeatApply(id: journal.id, stackID: "p:s", holder: holder)
    }
    let state = try database.stackState(stackID: "p:s")
    #expect(state.journal?.step == "validate")
    #expect(state.lease!.expiresAt > now)
    #expect(throws: ReconcileDatabaseError.self) {
        try database.heartbeatApply(id: journal.id, stackID: "p:s", holder: "foreign:1")
    }
    #expect(throws: ReconcileDatabaseError.self) {
        try database.heartbeatApply(id: "old-journal", stackID: "p:s", holder: holder)
    }
    #expect(throws: ReconcileDatabaseError.self) {
        _ = try database.beginApply(stackID: "p:s", holder: "other:\(ProcessInfo.processInfo.processIdentifier)",
                                    desiredHash: "a", payload: #"{"desired_hash":"a"}"#, resume: true)
    }
}

@Test func expiredLeaseCannotRenewAdvanceOrFinishAndOldOwnerCannotRegainIt() throws {
    var now = Date(timeIntervalSince1970: 1_000)
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: path) }
    let database = try StateDatabase(path: path, leaseDuration: 10, leaseNow: { now })
    let owner = "test:\(ProcessInfo.processInfo.processIdentifier)"
    let journal = try database.beginApply(stackID: "p:s", holder: owner, desiredHash: "a",
                                          payload: #"{"desired_hash":"a"}"#, resume: false)
    now.addTimeInterval(11)
    #expect(throws: ReconcileDatabaseError.self) {
        try database.heartbeatApply(id: journal.id, stackID: "p:s", holder: owner)
    }
    #expect(throws: ReconcileDatabaseError.self) {
        _ = try database.advanceApply(id: journal.id, stackID: "p:s", holder: owner,
                                      step: "ensure_images", status: "running", error: nil)
    }
    #expect(throws: ReconcileDatabaseError.self) {
        try database.finishApply(id: journal.id, stackID: "p:s", holder: owner, resourcesJSON: "[]")
    }
    #expect(throws: ReconcileDatabaseError.self) {
        _ = try database.beginApply(stackID: "p:s", holder: "new:1", desiredHash: "changed",
                                    payload: #"{"desired_hash":"changed"}"#, resume: true)
    }
    let resumed = try database.beginApply(stackID: "p:s", holder: "new:1", desiredHash: "a",
                                          payload: #"{"desired_hash":"a"}"#, resume: true)
    #expect(resumed.id == journal.id)
    #expect(throws: ReconcileDatabaseError.self) {
        try database.heartbeatApply(id: journal.id, stackID: "p:s", holder: owner)
    }
    try database.finishApply(id: resumed.id, stackID: "p:s", holder: "new:1", resourcesJSON: "[]")
}
