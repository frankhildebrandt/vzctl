import Foundation
import Testing
@testable import SupervisorKit

private func client(_ fixture: WireFixture) throws -> SupervisorClient {
    SupervisorClient(endpoint: try SupervisorEndpoint.resolve(environment: fixture.environment))
}

private func saveToken(_ token: String, in fixture: WireFixture) throws {
    let path = fixture.state.appendingPathComponent("api.token")
    try Data(token.utf8).write(to: path, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
}

@Test func unixRequestPreservesVMIDAsOneSegment() async throws {
    struct VM: Decodable, Sendable { let id: String }
    let fixture = try WireFixture { _, _ in .http(200, #"{"id":"project/vm"}"#) }
    defer { fixture.close() }
    // A real token file beside api.sock must be ignored for a peer-authenticated socket.
    try saveToken("fake-token-unused-on-unix", in: fixture)
    let id = "project/vm"
    let vm = try await client(fixture).get("/v1/vms/" + SupervisorClient.segment(id), as: VM.self)
    #expect(vm.id == id)
    let request = try #require(fixture.requests.first)
    #expect(request.path == "/v1/vms/project%2Fvm")
    #expect(request.headers["authorization"] == nil)
}

@Test func loopbackAuthenticationFollowsTokenRotation() async throws {
    let fixture = try WireFixture(.loopback) { _, _ in .http(200, "marker: true\n", mime: "text/yaml") }
    defer { fixture.close() }
    try saveToken("lab-token-first\n", in: fixture)
    let client = try client(fixture)
    guard case .text(let yaml) = try await client.request(path: "/v1/stacks/demo/config") else {
        Issue.record("Expected a text response for YAML")
        return
    }
    #expect(yaml == "marker: true\n")
    try saveToken("lab-token-second\n", in: fixture)
    _ = try await client.request(path: "/v1/stacks/demo/config")
    #expect(fixture.requests.map { $0.headers["authorization"] } == ["Bearer lab-token-first", "Bearer lab-token-second"])
    let address = String(fixture.listenSpec.dropFirst("tcp:".count))
    #expect(fixture.requests.allSatisfy { $0.headers["host"] == address && $0.headers["origin"] == nil })
}

@Test func malformedLoopbackTokenStaysOutOfDiagnostics() async throws {
    let fixture = try WireFixture(.loopback) { _, _ in .http(200, "{}") }
    defer { fixture.close() }
    let secret = "lab-only-do-not-print"
    try saveToken(secret + "\nsecond-line", in: fixture)
    do {
        _ = try await client(fixture).request(path: "/v1/version")
        Issue.record("Expected token validation to fail")
    } catch {
        #expect(!String(describing: error).contains(secret))
        #expect(!error.localizedDescription.contains(secret))
    }
    #expect(fixture.requests.isEmpty)
}

@Test(arguments: [401, 403, 404, 409])
func supervisorErrorsRetainStatusAndCode(status: Int) async throws {
    let codes = [401: "unauthorized", 403: "forbidden", 404: "not_found", 409: "conflict"]
    let code = try #require(codes[status])
    let authFailure = status == 401 || status == 403
    let token = "lab-token-for-errors"
    let message = authFailure ? "Rejected credential " + token : "Resource state changed"
    let fixture = try WireFixture(.loopback) { _, _ in
        .http(status, """
        {"error":{"code":"\(code)","message":"\(message)","details":{"kind":"vm"}}}
        """)
    }
    defer { fixture.close() }
    try saveToken(token, in: fixture)
    do {
        _ = try await client(fixture).request(path: "/v1/vms/project%2Fvm")
        Issue.record("Expected HTTP \(status) to throw")
    } catch let error as SupervisorAPIError {
        #expect(error.status == status)
        #expect(error.code == code)
        #expect(!error.localizedDescription.contains(token))
        #expect(!String(describing: error).contains(token))
        if !authFailure {
            #expect(error.message == message)
            let details = try #require(error.details)
            #expect(try JSONDecoder().decode([String: String].self, from: details)["kind"] == "vm")
        }
    }
    #expect(fixture.requests.count == 1)
}

@Test func readCanRecoverAfterDroppedReply() async throws {
    let fixture = try WireFixture { _, attempt in
        attempt == 1 ? .close : .http(200, "ready", mime: "text/plain")
    }
    defer { fixture.close() }
    guard case .text(let value) = try await client(fixture).request(path: "/v1/health") else {
        Issue.record("Expected successful retry")
        return
    }
    #expect(value == "ready")
    #expect(fixture.requests.map(\.method) == ["GET", "GET"])
}

@Test func droppedMutationReplyIsNeverReplayed() async throws {
    let fixture = try WireFixture { _, _ in .close }
    defer { fixture.close() }
    let body = Data(#"{"resume":true}"#.utf8)
    await #expect(throws: (any Error).self) {
        try await client(fixture).request(.post, path: "/v1/stacks/example/apply", body: body, contentType: "application/json")
    }
    let requests = fixture.requests
    #expect(requests.map(\.method) == ["POST"])
    #expect(requests.first?.body == body)
}

@Test func acceptedJobPollsOnlyItsOwnStatus() async throws {
    let fixture = try WireFixture { request, attempt in
        switch (request.method, request.path) {
        case ("POST", "/v1/stacks/sandbox/up"):
            return .http(202, #"{"jobId":"lab-42"}"#)
        case ("GET", "/v1/jobs/lab-42"):
            let status = attempt == 1 ? "running" : "succeeded"
            return .http(200, """
            {"jobId":"lab-42","kind":"stack.up","status":"\(status)","createdAt":"2026-01-01T10:00:00Z","updatedAt":"2026-01-01T10:00:01Z","log":["ready"]}
            """)
        default:
            return .http(404, #"{"error":{"code":"not_found","message":"no such endpoint"}}"#)
        }
    }
    defer { fixture.close() }
    let client = try client(fixture)
    guard case .accepted(let id) = try await client.request(.post, path: "/v1/stacks/sandbox/up") else {
        Issue.record("Expected 202 acceptance")
        return
    }
    let job = try await client.waitForJob(id, pollInterval: .milliseconds(5))
    #expect(job.jobId == "lab-42")
    #expect(job.status == .succeeded)
    #expect(fixture.requests.map(\.path) == ["/v1/stacks/sandbox/up", "/v1/jobs/lab-42", "/v1/jobs/lab-42"])
}


@Test func defaultEndpointUsesOnlyIsolatedStateAndParsesVersionScalar() async throws {
    let fixture = try WireFixture { _, _ in .http(200, #""0.3.0-test""#) }
    defer { fixture.close() }
    let endpoint = try SupervisorEndpoint.resolve(environment: ["VZCTL_STATE_DIR": fixture.state.path])
    #expect(try await SupervisorClient(endpoint: endpoint).version() == "0.3.0-test")
    #expect(fixture.requests.map(\.path) == ["/v1/version"])
}

@Test func nonLoopbackEndpointRejectedBeforeAnyRequest() {
    #expect(throws: SupervisorTransportError.invalidEndpoint) {
        try SupervisorEndpoint.resolve(environment: ["VZCTL_API_LISTEN": "tcp:192.0.2.1:8080"])
    }
}
