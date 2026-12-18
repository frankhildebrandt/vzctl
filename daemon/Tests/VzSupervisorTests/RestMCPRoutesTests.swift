import Foundation
import Testing
@testable import VzSupervisor

@Test func restMCPRoutesMapOntoTheCLIAndRejectInvalidInput() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let cli = root.appendingPathComponent("vzctl")
    let argv = root.appendingPathComponent("argv")
    try """
    #!/bin/sh
    printf '%s\\n' "$@" > "$(dirname "$0")/argv"
    echo '{"status":"ok","exit_code":0}'
    """.write(to: cli, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
    let router = RestRouter(jobs: RestJobRunner(stateDirectory: root, vzctlPath: cli.path),
                            database: database, stateDirectory: root)
    func run(_ method: String, _ path: String, _ body: String = "") -> Int {
        router.handle(RestHTTPRequest(method: method, path: path, query: [:], headers: [:],
                                      body: Data(body.utf8))).status
    }
    func captured() throws -> [String] {
        try String(contentsOf: argv, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    #expect(run("GET", "/v1/mcp") == 200)
    #expect(try captured() == ["mcp", "status", "--format", "json"])
    #expect(run("PUT", "/v1/mcp/service", #"{"enabled":true}"#) == 200)
    #expect(try captured() == ["services", "start", "mcp", "--format", "json"])
    #expect(run("PUT", "/v1/mcp/service", #"{"enabled":false}"#) == 200)
    #expect(try captured() == ["services", "stop", "mcp", "--format", "json"])
    for body in ["", "invalid", "{}", #"{"enabled":0}"#, #"{"enabled":"false"}"#,
                 #"{"enabled":true,"target":"all"}"#] {
        #expect(run("PUT", "/v1/mcp/service", body) == 400, "\(body)")
    }
    #expect(run("PUT", "/v1/mcp/service/net", #"{"enabled":false}"#) == 404)
    #expect(try captured() == ["services", "stop", "mcp", "--format", "json"])
    #expect(run("GET", "/v1/mcp/tokens") == 200)
    #expect(try captured() == ["mcp", "token", "list", "--format", "json"])
    #expect(run("POST", "/v1/mcp/tokens", #"{"name":" claude code ","scope":"control"}"#) == 200)
    let created = ["mcp", "token", "create", "--name", "claude code", "--scope", "control", "--format", "json"]
    #expect(try captured() == created)
    #expect(run("DELETE", "/v1/mcp/tokens/t_1a2b3c4d") == 200)
    #expect(try captured() == ["mcp", "token", "revoke", "t_1a2b3c4d", "--format", "json"])

    for body in [#"{"scope":"read"}"#, #"{"name":"--scope","scope":"read"}"#, #"{"name":"x"}"#,
                 #"{"name":"x","scope":"root"}"#] {
        #expect(run("POST", "/v1/mcp/tokens", body) == 400, "\(body)")
    }
    for id in ["T_1", "t-1", "t_1%0A", String(repeating: "a", count: 33), "..%2Fx"] {
        #expect(run("DELETE", "/v1/mcp/tokens/" + id) == 400, "\(id)")
    }
    #expect(run("PUT", "/v1/mcp/tokens") == 404)
    #expect(try captured() == ["mcp", "token", "revoke", "t_1a2b3c4d", "--format", "json"])
}
