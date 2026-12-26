import Foundation
import Testing
@testable import SupervisorKit

private func examplePlan() throws -> String {
    let suite = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let file = suite.appendingPathComponent("../../../../crates/vzctl/tests/golden/down-purge.json")
    return try String(contentsOf: file, encoding: .utf8)
}

private let project = SupervisorProject(id: "scope/demo", path: "/lab/demo", name: "demo")
private let base = "/v1/stacks/scope%2Fdemo"

@MainActor struct StackPurgeTests {
    @Test func previewAndConfirmationUseTheExactReviewedIDOnce() async throws {
        let example = try examplePlan()
        let fixture = try WireFixture { req, _ in
            switch req.path {
            case base + "/status":
                return .http(200, #"{"sections":{"apply":{"ok":true,"data":{"journal":null,"lease":null}}}}"#)
            case base + "/purge-plan": return .http(200, example)
            case base + "/purge": return .http(202, #"{"jobId":"confirmed"}"#)
            case "/v1/jobs/confirmed":
                return .http(200, #"{"jobId":"confirmed","kind":"stack.down","status":"failed","error":"purge plan changed"}"#)
            default: return .http(404, "{}")
            }
        }
        defer { fixture.close() }
        let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
        let model = ProjectOperations(project: project, client: client)
        await model.refreshStatus()
        model.submit(.purge, journalID: nil)
        #expect(!model.busy && model.operation == nil)
        let plan = try await model.readPurgePlan()
        #expect(plan.stackID == "shop:front" && plan.registryID == project.id)
        #expect(plan.executable && plan.configRevision.count == 64)
        let external = try #require(plan.actions.first { $0.external == true })
        #expect(external.action == .keep && external.vm_id == "shop/web")
        #expect(external.instance_id == "instance-web" && external.path?.hasSuffix(".raw") == true)
        #expect(plan.actions.contains { $0.read_only == true && $0.action == .keep })
        #expect(fixture.requests.map(\.method) == ["GET", "GET"])
        await #expect(throws: SupervisorProtocolError.self) {
            try await client.startStackOperation(.purge, projectID: "shop:front", purgePlan: plan)
        }
        await #expect(throws: SupervisorProtocolError.self) {
            try await client.startStackOperation(.down, projectID: project.id, purgePlan: plan)
        }
        model.submit(.purge, journalID: nil, purgePlan: plan)
        model.submit(.purge, journalID: nil, purgePlan: plan)
        let deadline = ContinuousClock.now + .seconds(5)
        while model.busy {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.job?.status == .failed && model.operationError != nil)
        #expect(fixture.requests.map(\.path) == [base + "/status", base + "/purge-plan", base + "/status",
                                                base + "/purge", "/v1/jobs/confirmed", base + "/status"])
        let submissions = fixture.requests.filter { $0.method == "POST" }
        #expect(submissions.count == 1)
        let post = try #require(submissions.first)
        #expect(try JSONDecoder().decode([String: String].self, from: post.body) == ["planId": plan.planID])
        #expect(StackOperation.purge.jobKind == "stack.down")
    }

    @Test func unresolvedItemsBlockEvenIfTheServerReportsExecutable() async throws {
        let text = try examplePlan().replacingOccurrences(of: #""action": "delete""#, with: #""action": "unresolved""#)
        let fixture = try WireFixture { _, _ in .http(200, text) }
        defer { fixture.close() }
        let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
        let plan = try await client.stackPurgePlan(project.id)
        #expect(!plan.executable && plan.actions.contains { $0.action == .unresolved })
        await #expect(throws: SupervisorProtocolError.self) {
            try await client.startStackOperation(.purge, projectID: project.id, purgePlan: plan)
        }
        #expect(fixture.requests.map(\.method) == ["GET"])
    }

    @Test func invalidPreviewsAndOldSupervisorsNeverFallBackToDown() async throws {
        let example = try examplePlan()
        for invalid in [
            "{}", example.replacingOccurrences(of: #""dry_run": true"#, with: #""dry_run": false"#),
            example.replacingOccurrences(of: #""action": "delete""#, with: #""action": "other""#),
            example.replacingOccurrences(of: "instance-db", with: ""),
            example.replacingOccurrences(of: String(repeating: "a", count: 64), with: "--force")
        ] {
            let fixture = try WireFixture { _, _ in .http(200, invalid) }
            defer { fixture.close() }
            let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
            await #expect(throws: (any Error).self) { try await client.stackPurgePlan(project.id) }
            #expect(fixture.requests.map(\.path) == [base + "/purge-plan"])
        }
        let fixture = try WireFixture { req, _ in
            if req.method == "GET" { return .http(200, example) }
            return .http(404, #"{"error":{"code":"not_found"}}"#)
        }
        defer { fixture.close() }
        let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
        let plan = try await client.stackPurgePlan(project.id)
        await #expect(throws: SupervisorAPIError.self) {
            try await client.startStackOperation(.purge, projectID: project.id, purgePlan: plan)
        }
        #expect(fixture.requests.map(\.path) == [base + "/purge-plan", base + "/purge"])
    }
}
