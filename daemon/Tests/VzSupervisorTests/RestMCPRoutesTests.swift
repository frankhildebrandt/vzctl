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
    let tokens = "/v1/mcp/tokens"
    let base = ["mcp", "token", "create", "--name", "agent", "--scope", "read"]
    let format = ["--format", "json"]
    #expect(run("POST", tokens + "/restricted", #"{"name":"agent","scope":"read"}"#) == 400)
    #expect(run("POST", tokens + "/other", #"{"name":"agent","scope":"read"}"#) == 404)
    #expect(run("POST", tokens + "/restricted", #"{"name":"agent","scope":"read","stackId":"team/shop"}"#) == 200)
    #expect(try captured() == base + ["--stack-id", "team/shop"] + format)
    #expect(run("POST", tokens, #"{"name":"agent","scope":"read","stackId":"team/shop","ttlSeconds":3600}"#) == 200)
    #expect(try captured() == base + ["--stack-id", "team/shop", "--ttl-seconds", "3600"] + format)
    #expect(run("POST", tokens, #"{"name":"agent","scope":"read","ttlSeconds":1}"#) == 200)
    #expect(try captured() == base + ["--ttl-seconds", "1"] + format)
    #expect(run("POST", tokens, #"{"name":"agent","scope":"read","stackId":"group?one#"}"#) == 200)
    #expect(try captured() == base + ["--stack-id", "group?one#"] + format)
    for field in [
        #""stackId":null"#, #""stackId":" ""#, #""stackId":"--format""#, #""stackId":"a\u0000b""#,
        #""stackId":false"#, #""stack_id":"other""#, #""project":"lab""#, #""ttlSeconds":null"#,
        #""ttlSeconds":true"#, #""ttlSeconds":"1""#, #""ttlSeconds":-1"#, #""ttlSeconds":0"#,
        #""ttlSeconds":1.5"#, #""ttlSeconds":4294967296"#, #""ttl":1"#,
    ] {
        #expect(run("POST", tokens, #"{"name":"agent","scope":"read",\#(field)}"#) == 400, "\(field)")
    }
    for body in ["{", "[]", #"{"name":"agent","scope":"admin","ttlSeconds":1}"#,
                 #"{"name":"agent","scope":"control","stackId":"shop"}"#] {
        #expect(run("POST", tokens, body) == 400, "\(body)")
    }
    #expect(try captured() == base + ["--stack-id", "group?one#"] + format)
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
