import Foundation
import Testing
@testable import VzSupervisor

/// Routes of `/v1/projects/{project}/{containers,images,volumes}` against a
/// CLI that records its arguments.
@Test func restDockerRoutesMapToTheCLI() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let cli = root.appendingPathComponent("vzctl")
    let argv = root.appendingPathComponent("argv")
    try """
    #!/bin/sh
    printf '%s\\n' "$@" > "$(dirname "$0")/argv"
    echo '{"status":"ok","summary":{}}'
    """.write(to: cli, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
    let router = RestRouter(jobs: RestJobRunner(stateDirectory: root, vzctlPath: cli.path),
                            database: database, stateDirectory: root)
    func call(_ method: String, _ path: String, query: [String: String] = [:], body: String = "") -> Int {
        router.handle(RestHTTPRequest(method: method, path: "/v1/projects/blue/" + path, query: query,
                                      headers: [:], body: Data(body.utf8))).status
    }
    func arguments() throws -> [String] {
        try String(contentsOf: argv, encoding: .utf8).split(separator: "\n").map(String.init)
    }
    let read = ["docker", "--project", "blue", "--no-start", "--format", "json"]
    let write = ["docker", "--project", "blue", "--format", "json"]
    let routes: [(String, String, [String: String], String, [String])] = [
        ("GET", "containers", [:], "", read + ["ps", "--all"]),
        ("GET", "containers/web", [:], "", read + ["inspect", "web"]),
        ("GET", "containers/web/logs", [:], "", read + ["logs", "--tail", "500", "web"]),
        ("GET", "containers/web/logs", ["tail": "20"], "", read + ["logs", "--tail", "20", "web"]),
        ("POST", "containers/web/restart", [:], "", write + ["restart", "web"]),
        ("DELETE", "containers/web", [:], "", write + ["rm", "web"]),
        ("DELETE", "containers/web", ["force": "true"], "", write + ["rm", "--force", "web"]),
        ("GET", "images", [:], "", read + ["image", "ls"]),
        ("DELETE", "images/ghcr.io%2Fa%2Fb:1", [:], "", write + ["image", "rm", "ghcr.io/a/b:1"]),
        ("POST", "images/prune", [:], "", write + ["image", "prune"]),
        ("GET", "volumes", [:], "", read + ["volume", "ls"]),
        ("POST", "volumes", [:], #"{"name":"data"}"#, write + ["volume", "create", "data"]),
        ("DELETE", "volumes/data", [:], "", write + ["volume", "rm", "data"]),
    ]
    for (method, path, query, body, expected) in routes {
        #expect(call(method, path, query: query, body: body) == 200, "\(method) \(path)")
        #expect(try arguments() == expected, "\(method) \(path)")
    }
    let last = try arguments()
    #expect(call("GET", "containers/web/logs", query: ["tail": "many"]) == 400)
    #expect(call("DELETE", "volumes/--all") == 400)
    #expect(call("POST", "volumes", body: "{}") == 400)
    #expect(call("POST", "images/pull", body: #"{"image":"-x"}"#) == 400)
    #expect(call("PATCH", "volumes/data") == 404)
    #expect(try arguments() == last)
    #expect(call("POST", "images/pull", body: #"{"image":"alpine:3"}"#) == 202)
}
