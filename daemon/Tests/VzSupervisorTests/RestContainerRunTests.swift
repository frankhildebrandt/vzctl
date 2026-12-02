import Foundation
import Testing
@testable import VzSupervisor

@Test func restDockerRunForwardsOptionsAndPreservesGuestArgumentBoundaries() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let cli = root.appendingPathComponent("vzctl")
    let argv = root.appendingPathComponent("argv")
    try """
    #!/bin/sh
    printf '%s\\n' "$@" > "$(dirname "$0")/argv"
    echo '{"status":"ok","summary":{"container_id":"fixture"}}'
    """.write(to: cli, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
    let router = RestRouter(jobs: RestJobRunner(stateDirectory: root, vzctlPath: cli.path),
                            database: database, stateDirectory: root)
    func run(_ body: String) -> RestHTTPResponse {
        router.handle(RestHTTPRequest(method: "POST", path: "/v1/projects/blue/containers",
                                      query: [:], headers: [:], body: Data(body.utf8)))
    }
    func captured() throws -> [String] {
        try String(contentsOf: argv, encoding: .utf8).split(separator: "\n").map(String.init)
    }
    let prefix = ["docker", "run", "--project", "blue", "--format", "json"]
    #expect(run(#"{"image":"redis:7"}"#).status == 200)
    #expect(try captured() == prefix + ["--image", "redis:7"])
    let body = #"{"image":"alpine","name":"demo","env":["A=1","B=two words"],"ports":["127.0.0.1:8000:80"],"cmd":["echo","--project","another","--format","hello world"]}"#
    #expect(run(body).status == 200)
    let options = ["--name", "demo", "--env", "A=1", "--env", "B=two words", "-p", "127.0.0.1:8000:80"]
    let expected = prefix + options + ["--image", "alpine", "--", "echo", "--project", "another", "--format", "hello world"]
    #expect(try captured() == expected)
    #expect(run(#"{"image":"alpine","env":["--project","other"]}"#).status == 400)
    #expect(run(#"{"image":"alpine","ports":[443]}"#).status == 400)
    #expect(try captured() == expected)
}
