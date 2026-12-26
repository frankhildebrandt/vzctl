import Foundation
import Testing
@testable import SupervisorKit

private let envelope = #""apiVersion":"vzctl.dev/v1","status":"ok","exit_code":0"#

@Test func mcpAccessDecodesCLIEnvelopesAndSendsRequests() async throws {
    let fixture = try WireFixture { req, _ in
        switch (req.method, req.path) {
        case ("GET", "/v1/mcp"):
            .http(200, #"{"# + envelope + #","command":"mcp.status","summary":{"message":"ok"},"mcp":{"url":"http://127.0.0.1:7319/mcp","listen":"127.0.0.1:7319","protocol_version":"2026-07-28","service":{"label":"com.vzctl.mcp","installed":true,"loaded":false},"token_count":1}}"#)
        case ("GET", "/v1/mcp/tokens"):
            .http(200, #"{"# + envelope + #","command":"mcp.token.list","tokens":[{"id":"t_1a2b3c4d","name":"claude-code","scope":"control","created_unix":1764950000}]}"#)
        case ("POST", "/v1/mcp/tokens"):
            .http(200, #"{"# + envelope + #","command":"mcp.token.create","token":{"id":"t_9","name":"ci","scope":"admin","created_unix":1764950001,"secret":"vzmcp_abc"}}"#)
        case ("DELETE", "/v1/mcp/tokens/t_9"):
            .http(200, #"{"# + envelope + #","command":"mcp.token.revoke","summary":{"changed":true},"token":{"id":"t_9"}}"#)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))

    let status = try await api.mcpStatus()
    #expect(status.url == "http://127.0.0.1:7319/mcp")
    #expect(status.protocolVersion == "2026-07-28")
    #expect(status.service == .init(label: "com.vzctl.mcp", installed: true, loaded: false))
    #expect(status.tokenCount == 1)

    let tokens = try await api.mcpTokens()
    #expect(tokens.map(\.id) == ["t_1a2b3c4d"])
    #expect(tokens.first?.scope == .control)
    #expect(tokens.first?.created == Date(timeIntervalSince1970: 1764950000))
    #expect(tokens.first?.stackID == nil && tokens.first?.expires == nil)

    let issued = try await api.createMCPToken(name: "ci", scope: .admin)
    #expect(issued.token.name == "ci" && issued.token.scope == .admin && issued.secret == "vzmcp_abc")
    let body = try #require(fixture.requests.last { $0.method == "POST" }?.body)
    #expect(try JSONSerialization.jsonObject(with: body) as? [String: String] == ["name": "ci", "scope": "admin"])

    try await api.revokeMCPToken(id: "t_9")
    #expect(fixture.requests.last?.path == "/v1/mcp/tokens/t_9")
}

@Test func mcpReadTokenKeepsRegistryAndRuntimeNamesSeparate() throws {
    let response = #"{"id":"t_1","name":"support","scope":"read","created_unix":100,"stack_id":"team/shop","project":"lab","stack_path":"/tmp/fixture","expires_unix":160}"#
    let token = try JSONDecoder().decode(MCPToken.self, from: Data(response.utf8))
    #expect(token.stackID == "team/shop" && token.project == "lab")
    #expect(token.stackPath == "/tmp/fixture")
    #expect(token.expires == Date(timeIntervalSince1970: 160))
}

@Test func mcpRevokeSurfacesCLIFailure() async throws {
    let fixture = try WireFixture { _, _ in
        .http(200, #"{"apiVersion":"vzctl.dev/v1","command":"mcp.token.revoke","status":"fail","exit_code":4,"summary":{"message":"token not found"}}"#)
    }
    defer { fixture.close() }
    let api = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    await #expect(throws: SupervisorAPIError.self) { try await api.revokeMCPToken(id: "t_missing") }
}

@Test func mcpServiceSwitchRefreshesTheActualStateAndReportsFailures() async throws {
    let fixture = try WireFixture { req, _ in
        switch (req.method, req.path) {
        case ("PUT", "/v1/mcp/service") where req.body == Data(#"{"enabled":true}"#.utf8):
            .http(200, #"{"status":"ok","exit_code":0}"#)
        case ("PUT", "/v1/mcp/service") where req.body == Data(#"{"enabled":false}"#.utf8):
            .http(200, #"{"status":"fail","exit_code":25}"#)
        case ("GET", "/v1/mcp"):
            .http(200, #"{"mcp":{"url":"http://127.0.0.1:7319/mcp","listen":"127.0.0.1:7319","protocol_version":"2026-07-28","service":{"label":"com.vzctl.mcp","installed":true,"loaded":true},"token_count":1}}"#)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let started = try await api.setMCPEnabled(true)
    #expect(started.service.loaded)
    do {
        _ = try await api.setMCPEnabled(false)
        Issue.record("The CLI failed to stop MCP")
    } catch let error as SupervisorAPIError {
        #expect(error.exitCode == 25)
    }
    #expect(fixture.requests.map(\.method) == ["PUT", "GET", "PUT"])
}

@Test func mcpClientSnippetsEmbedURLAndSecret() throws {
    let snippets = MCPClientSnippets(url: "http://127.0.0.1:7319/mcp", secret: "vzmcp_abc")
    #expect(snippets.claudeCode
        == #"claude mcp add --transport http vzctl http://127.0.0.1:7319/mcp --header "Authorization: Bearer vzmcp_abc""#)
    let json = try #require(JSONSerialization.jsonObject(with: Data(snippets.json.utf8)) as? [String: Any])
    let server = try #require((json["mcpServers"] as? [String: Any])?["vzctl"] as? [String: Any])
    #expect(server["type"] as? String == "http")
    #expect(server["url"] as? String == "http://127.0.0.1:7319/mcp")
    #expect(server["headers"] as? [String: String] == ["Authorization": "Bearer vzmcp_abc"])
    #expect(snippets.json.contains("http://127.0.0.1:7319/mcp"))
}
