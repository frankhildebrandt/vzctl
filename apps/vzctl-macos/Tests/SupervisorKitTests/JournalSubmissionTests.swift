import Foundation
import Testing
@testable import SupervisorKit

private func journal(_ id: String, purge: Bool) -> String {
    #"{"id":"\#(id)","status":"failed","step":"stop","mode":"down","purge":\#(purge),"resumable":true}"#
}

@MainActor struct JournalSubmissionTests {
    private func waitForSubmission(_ model: ProjectOperations) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while model.busy {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test(arguments: ["original", "replacement"])
    func stackRejectsAnUnconfirmedPurge(afterRefresh id: String) async throws {
        let fixture = try WireFixture { request, count in
            guard request.path == "/v1/stacks/demo/status" else { return .http(400, "{}") }
            let current = count == 1 ? journal("original", purge: false) : journal(id, purge: true)
            return .http(200, #"{"sections":{"apply":{"ok":true,"data":{"journal":\#(current),"lease":null}}}}"#)
        }
        defer { fixture.close() }
        let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
        let project = SupervisorProject(id: "demo", path: "/lab/demo", name: "demo")
        let model = ProjectOperations(project: project, client: client)
        await model.refreshStatus()
        model.submit(.resume, journalID: "original")
        try await waitForSubmission(model)
        #expect(model.status?.recovery?.journal?.purge == true)
        #expect(model.operationError?.text(.enUS).contains("journal") == true)
        #expect(fixture.requests.map(\.method) == ["GET", "GET"])
    }

    @Test(arguments: [("unknown", false), ("down", false), ("up", true), ("apply", true)])
    func resumeOnlyForcesKnownApplyModes(mode: String, expectForce: Bool) async throws {
        let fixture = try WireFixture { request, _ in
            if request.path.hasSuffix("/status") {
                let current = #"{"id":"j7","status":"failed","step":"stop","mode":"\#(mode)"}"#
                return .http(200, #"{"sections":{"apply":{"ok":true,"data":{"journal":\#(current),"lease":null}}}}"#)
            }
            if request.method == "POST" { return .http(202, #"{"jobId":"resumed"}"#) }
            return .http(200, #"{"jobId":"resumed","status":"succeeded"}"#)
        }
        defer { fixture.close() }
        let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
        let project = SupervisorProject(id: "demo", path: "/lab/demo", name: "demo")
        let model = ProjectOperations(project: project, client: client)
        await model.refreshStatus()
        model.submit(.resume, journalID: "j7", force: true)
        try await waitForSubmission(model)
        let posts = fixture.requests.filter { $0.method == "POST" }
        let expected = expectForce ? #"{"force":true,"journalId":"j7","resume":true}"# : #"{"journalId":"j7","resume":true}"#
        #expect(posts.map { String(decoding: $0.body, as: UTF8.self) } == [expected])
    }

    @Test func unsupportedRecoveryNeverFallsBackToAnUnconditionalApply() async throws {
        let fixture = try WireFixture { request, _ in
            if request.path.hasSuffix("/apply") { return .http(202, #"{"jobId":"unsafe"}"#) }
            return .http(404, #"{"error":{"code":"not_found"}}"#)
        }
        defer { fixture.close() }
        let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
        for operation: StackOperation in [.resume, .abort] {
            await #expect(throws: (any Error).self) {
                try await client.startStackOperation(operation, projectID: "demo", journalID: "j1")
            }
            #expect(operation.jobKind == "stack.apply")
        }
        #expect(fixture.requests.map(\.path) == Array(repeating: "/v1/stacks/demo/recover", count: 2))
    }

    @Test func missingJournalIDNeverSubmitsRecovery() async throws {
        let fixture = try WireFixture { _, _ in .http(202, #"{"jobId":"unexpected"}"#) }
        defer { fixture.close() }
        let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
        for operation: StackOperation in [.resume, .abort] {
            await #expect(throws: SupervisorProtocolError.self) {
                try await client.startStackOperation(operation, projectID: "demo")
            }
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test(arguments: ["original", "replacement"])
    func gitRecoveryRechecksTheJournalBehindTheFailedUpdate(afterRefresh id: String) async throws {
        let fixture = try WireFixture { request, count in
            switch request.path {
            case "/v1/stacks/demo/sources":
                return .http(200, #"{"autoApply":false,"pending":{"result":"failed"},"sources":[],"hooks":{}}"#)
            case "/v1/stacks/demo/diff":
                let current = count == 1 ? journal("original", purge: false) : journal(id, purge: true)
                return .http(200, #"{"actions":[],"journal":\#(current)}"#)
            default:
                return .http(202, #"{"jobId":"resumed"}"#)
            }
        }
        defer { fixture.close() }
        let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
        let model = StackSourcesModel(stackID: "demo", api: client)
        await model.refresh()
        let original = try #require(model.journal)
        await model.recoverJournal(.resume, confirmed: original)
        #expect(model.actionError?.text(.enUS).contains("journal") == true)
        #expect(fixture.requests.allSatisfy { $0.method == "GET" })
        let current = try #require(model.journal)
        #expect(current.id == id && current.purge == true)
        await model.recoverJournal(.resume, confirmed: current)
        #expect(model.actionError == nil)
        let posts = fixture.requests.filter { $0.method == "POST" }
        #expect(posts.map(\.path) == ["/v1/stacks/demo/recover"])
        #expect(posts.map { String(decoding: $0.body, as: UTF8.self) } == [#"{"journalId":"\#(id)","resume":true}"#])
    }
}
