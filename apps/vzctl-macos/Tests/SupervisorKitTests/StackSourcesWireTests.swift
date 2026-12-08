import Foundation
import Testing
@testable import SupervisorKit

private func client(_ fixture: WireFixture) throws -> SupervisorClient {
    SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
}

private let hash = String(repeating: "ab", count: 32)

private let snapshot = #"""
{"autoApply":true,"pausedUntil":"4001-01-01T00:00:00Z","trustedHooksHash":null,
 "pending":{"result":"awaiting_confirmation","reason":"plan has 1 breaking action(s)","since":"2026-12-08T09:00:00Z",
  "breaking":[{"action":"recreate","kind":"vm","name":"web","breaking":true,"reason":"disk changed"}],"hooks_hash":null},
 "pollSeconds":300,"lastFetchAt":"2026-12-08T09:00:00Z","lastError":null,"updateJobId":null,
 "sources":[{"name":"self","kind":"path","dir":"/lab","tracking":"auto","branch":"main","head":"aaa","upstream":"origin/main",
  "ahead":0,"behind":2,"dirty":false,"state":"update_available",
  "commits":[{"sha":"bbb","subject":"Add web","author":"Frank","date":"2026-12-08T08:00:00+01:00"}]},
  {"name":"app","kind":"url","dir":"/state/app","tracking":"main","branch":null,"head":null,"upstream":null,
  "ahead":0,"behind":0,"dirty":false,"state":"something_new","commits":[]}],
 "hooks":{"self":{"postApply":["make lab-update"]}},"hooksHash":"\#(hash)",
 "activeJob":{"jobId":"j1","projectId":"s1","projectPath":"/lab","operation":"sources.update","status":"running"}}
"""#

@Test func sourcesSnapshotDecodesStatesPendingHooksAndTheActiveUpdate() async throws {
    let fixture = try WireFixture { request, _ in
        request.path == "/v1/stacks/s%2F1/sources" ? .http(200, snapshot) : .http(404, #"{"error":{"code":"not_found"}}"#)
    }
    defer { fixture.close() }
    let value = try await client(fixture).stackSources("s/1")
    #expect(value.autoApply && value.isPaused())
    #expect(value.hasUpdate)
    #expect(value.sources[0].commits.first?.subject == "Add web")
    #expect(value.sources[1].state == .unknown)
    #expect(value.pending?.awaitsConfirmation == true)
    #expect(value.pending?.breaking?.first?.name == "web")
    #expect(value.hooks["self"]?.postApply == ["make lab-update"])
    #expect(!value.hooksTrusted)
    #expect(value.activeJob?.operation == .sourcesUpdate)
}

@Test func updateSendsConfirmationAndTrustedHooks() async throws {
    let fixture = try WireFixture { request, _ in
        request.method == "POST" && request.path == "/v1/stacks/s1/sources/update"
            ? .http(202, #"{"jobId":"j9"}"#) : .http(404, "{}")
    }
    defer { fixture.close() }
    let job = try await client(fixture).updateStackSources("s1", confirm: true, trustHooks: hash)
    #expect(job == "j9")
    let body = try JSONSerialization.jsonObject(with: fixture.requests[0].body) as? [String: Any]
    #expect(body?["confirm"] as? Bool == true)
    #expect(body?["trustHooks"] as? String == hash)
}

@Test func settingsChangeSendsOnlyTheChangedFields() async throws {
    let fixture = try WireFixture { request, _ in
        request.method == "PUT" ? .http(200, snapshot) : .http(204, "")
    }
    defer { fixture.close() }
    let api = try client(fixture)
    _ = try await api.changeStackSources("s1", StackSourcesChange(pause: .forever))
    _ = try await api.changeStackSources("s1", StackSourcesChange(autoApply: false, pause: .resume, dismissPending: true))
    try await api.fetchStackSources("s1")
    let bodies = fixture.requests.prefix(2).map { String(decoding: $0.body, as: UTF8.self) }
    #expect(bodies[0] == #"{"pausedUntil":"forever"}"#)
    #expect(bodies[1] == #"{"autoApply":false,"dismissPending":true,"pausedUntil":null}"#)
    #expect(fixture.requests[2].path == "/v1/stacks/s1/sources/fetch")
}

@Test func sourcesUpdateJobsAreFollowedAsStackOperations() {
    #expect(StackOperation.sourcesUpdate.jobKind == "stack.sources.update")
    #expect(StackOperation.purge.jobKind == "stack.down")
    #expect(StackOperation.resume.jobKind == "stack.apply")
}

@Test func hookTrustIsGrantedByHashAndRevokedWithNull() throws {
    let grant = try StackSourcesChange(trust: .grant(hash: hash)).body()
    let revoke = try StackSourcesChange(trust: .revoke).body()
    #expect(String(decoding: grant, as: UTF8.self) == #"{"trustedHooksHash":"\#(hash)"}"#)
    #expect(String(decoding: revoke, as: UTF8.self) == #"{"trustedHooksHash":null}"#)
}

@Test func worktreeActionsUseExactRefsAndExplicitResetConfirmation() async throws {
    let route = "/v1/stacks/s%2F1/sources/self"
    let fixture = try WireFixture { request, _ in
        switch (request.method, request.path) {
        case ("GET", route + "/branches"):
            .http(200, #"{"branches":[{"ref":"refs/remotes/origin/topic/ui","name":"origin/topic/ui"}]}"#)
        case ("POST", route + "/switch"), ("POST", route + "/reset"):
            .http(200, snapshot)
        default:
            .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let branches = try await api.stackSourceBranches("s/1", source: "self")
    let branch = try #require(branches.first)
    #expect(branch.isRemote && branch.name == "origin/topic/ui")
    _ = try await api.switchStackSource("s/1", source: "self", ref: branch.ref)
    _ = try await api.switchStackSource("s/1", source: "self", ref: nil)
    _ = try await api.resetStackSource("s/1", source: "self")
    let bodies = try fixture.requests.dropFirst().map { try JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
    try #require(bodies.count == 3)
    #expect(bodies[0]?["ref"] as? String == "refs/remotes/origin/topic/ui")
    #expect(bodies[1]?["ref"] is NSNull)
    #expect(bodies[2]?["confirm"] as? Bool == true)
}
