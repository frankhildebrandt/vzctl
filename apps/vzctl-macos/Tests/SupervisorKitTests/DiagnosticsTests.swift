import Foundation
import Testing
@testable import SupervisorKit

@Test func doctorRetainsFailedChecksAndAdminCancellationIsTerminal() async throws {
    let f = try WireFixture { req, _ in
        if req.path == "/v1/doctor" {
            return .http(200, #"{"command":"doctor","status":"fail","exit_code":19,"checks":[{"id":"supervisor.health","status":"fail","message":"fixture only"}],"summary":{"ok":0,"warnings":0,"failures":1}}"#)
        }
        return .http(500, #"{"error":{"code":"internal","message":"User canceled. (-128)"}}"#)
    }
    defer { f.close() }
    let client = SupervisorClient(endpoint: try SupervisorEndpoint.resolve(environment: f.environment))
    #expect(try await client.doctor().checks.first?.status == "fail")
    for action: HostAction in [.installBindHelper, .resolver(install: true, projectFolder: f.state),
                               .resolver(install: false, projectFolder: f.state)] {
        await #expect(throws: SettingsError.adminCancelled) { try await client.perform(action) }
    }
    #expect(f.requests.map { $0.method + " " + $0.path } ==
            ["GET /v1/doctor", "POST /v1/dns/bind-helper", "POST /v1/dns/resolver", "DELETE /v1/dns/resolver"])
    #expect(try JSONDecoder().decode([String: String].self, from: f.requests[2].body) ==
            ["config": f.state.appending(path: "hypernetwork.config.yaml").path])
}

@Test @MainActor func debugResultsAndSessionReportsExcludeFreeFormSecrets() async throws {
    let f = try WireFixture { _, attempt in
        attempt == 1
            ? .http(200, #"{"result":{"rowCount":1,"columns":["data"],"rows":[["arbitrary credential"]]},"exec":{"stderr":"token=private"}}"#)
            : .http(400, #"{"error":{"code":"private-code","message":"raw-secret","details":{"password":"secret"}}}"#)
    }
    defer { f.close() }
    let client = SupervisorClient(endpoint: try SupervisorEndpoint.resolve(environment: f.environment))
    let history = SessionDiagnostics()
    let query = DebugQuery.postgres("SELECT 'query-secret'")
    let result = try await client.query(query, stack: "lab/1", source: "source-secret")
    #expect(result.display.contains("arbitrary credential") && !result.display.contains("private"))
    #expect(result.report == "postgresQuery · OK · rows=1")
    do {
        _ = try await client.query(query, stack: "lab/1", source: "source-secret")
        Issue.record("Expected a query error")
    } catch { history.record(query.operation, DiagnosticIssue(error)) }
    #expect(history.entries.count == 1)
    let report = try #require(history.entries.first?.report)
    #expect(report.contains("postgresQuery") && report.contains("HTTP 400"))
    #expect(!report.contains("secret") && !report.contains("private") && !report.contains("credential"))
    #expect(f.requests.map(\.path) == Array(repeating: "/v1/stacks/lab%2F1/debug/postgres/query", count: 2))
}

/// The supervisor also answers 409 `conflict` for a second job or a busy VM bundle.
@Test func onlyAChangedFileIsReportedAsAFile() {
    let conflict = NativeLanguage.enUS.message("conflict")
    #expect(conflict.contains("Another operation") && !conflict.contains("file"))
    #expect(NativeLanguage.deDE.message("changed").contains("Datei"))
}

@Test func unreachableSupervisorGivesAnOfflineDiagnosis() async throws {
    let endpoint = try SupervisorEndpoint.resolve(environment: ["VZCTL_API_LISTEN": "unix:/tmp/\(UUID()).sock"])
    do {
        _ = try await SupervisorClient(endpoint: endpoint).doctor()
        Issue.record("Expected an unavailable supervisor")
    } catch { #expect(DiagnosticIssue(error).reason == "offline") }
}

@Test func mysqlAndNatsKeepArgumentsInTheirScopedRoutes() async throws {
    let f = try WireFixture { req, _ in
        if req.path.contains("/streams?") { return .http(200, #"{"streams":[]}"#) }
        if req.path.hasSuffix("/sub") { return .http(200, #"{"messages":[]}"#) }
        if req.path.hasSuffix("/get") { return .http(200, #"{"value":"sample","exec":{"stderr":"hidden"}}"#) }
        return .http(200, #"{"result":{"rowCount":0,"columns":[],"rows":[]}}"#)
    }
    defer { f.close() }
    let client = SupervisorClient(endpoint: try SupervisorEndpoint.resolve(environment: f.environment))
    for query: DebugQuery in [.mysql("SELECT 1"), .streams, .subscribe("a.>"), .value(bucket: "a", key: "b")] {
        let result = try await client.query(query, stack: "lab", source: "nats/1")
        #expect(!result.display.contains("hidden"))
    }
    #expect(f.requests.map { $0.method + " " + $0.path } == [
        "POST /v1/stacks/lab/debug/mysql/query", "GET /v1/stacks/lab/debug/nats/streams?source=nats%2F1",
        "POST /v1/stacks/lab/debug/nats/sub", "POST /v1/stacks/lab/debug/nats/kv/get"])
    #expect(try JSONDecoder().decode([String: String].self, from: f.requests[3].body) ==
            ["source": "nats/1", "bucket": "a", "key": "b"])
}
