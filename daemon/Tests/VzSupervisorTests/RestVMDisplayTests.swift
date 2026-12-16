import Foundation
import Testing
import VzDaemonKit
@testable import VzSupervisor

@Test func displayOnlyOpensOnTheRequestedRunningHelper() throws {
    let root = URL(fileURLWithPath: "/tmp/vzd-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try SupervisorServer(stateDirectory: root)
    defer { server.stop() }
    let router = RestRouter(jobs: RestJobRunner(stateDirectory: root), database: server.database, stateDirectory: root)
    router.server = server
    let id = "lab/desk"
    let request = RestHTTPRequest(method: "POST", path: "/v1/vms/lab%2Fdesk/display",
                                  query: [:], headers: [:], body: Data())
    let stopped = router.handle(request)
    #expect(stopped.status == 400)
    let failure = try JSONDecoder().decode([String: [String: String]].self, from: stopped.body)
    #expect(failure["error"]?["message"] == "VM lab/desk is not running")
    #expect(server.helperProcesses.isEmpty)
    let headless = try #require(HelperRecord(params: .object([
        "vm_id": .string(id), "state": .string("running"), "pid": .number(999999), "bundle": .string(root.path)
    ])))
    server.helpers[id] = headless
    let disabled = router.handle(request)
    #expect(disabled.status == 400)
    #expect(String(decoding: disabled.body, as: UTF8.self).contains("graphics"))
    let params: JSONValue = .object(["vm_id": .string(id), "state": .string("running"), "graphics": .bool(true),
                                     "pid": .number(999999), "bundle": .string(root.path)])
    let record = try #require(HelperRecord(params: params))
    server.helpers[id] = record
    guard case let .object(fields) = record.json else { Issue.record("missing record"); return }
    #expect(fields["graphics"] == .bool(true))

    let directory = root.appendingPathComponent("helpers")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let path = directory.appendingPathComponent(StateFileName.socketComponent(id) + ".sock").path
    let helper = UDSJSONRPCServer(socketPath: path) { data, _ in
        guard let rpc = try? JSONRPCFraming.decode(JSONRPCRequest.self, from: data),
              rpc.method == "display.open", rpc.params == .object(["vm_id": .string(id)]) else { return .close }
        return .respond(JSONRPCResponse(result: .object(["opened": .bool(true), "vm_id": .string(id)]), id: rpc.id ?? .null))
    }
    try helper.start()
    defer { helper.stop() }
    let response = router.handle(request)
    #expect(response.status == 200)
    #expect(try JSONDecoder().decode(JSONValue.self, from: response.body) == .object(["opened": .bool(true), "vm_id": .string(id)]))
}

@Test func vmGraphicsRESTForwardsOnlyBooleanResourceValues() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let cli = root.appendingPathComponent("vzctl")
    try """
    #!/bin/sh
    printf '%s\\n' "$@" > "$(dirname "$0")/argv"
    echo '{"status":"ok"}'
    """.write(to: cli, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
    let router = RestRouter(jobs: RestJobRunner(stateDirectory: root, vzctlPath: cli.path),
                            database: database, stateDirectory: root)
    func run(_ method: String, _ path: String, _ body: String) -> Int {
        router.handle(RestHTTPRequest(method: method, path: path, query: [:], headers: [:], body: Data(body.utf8))).status
    }
    func args() throws -> [String] {
        try String(contentsOf: root.appendingPathComponent("argv"), encoding: .utf8).split(separator: "\n").map(String.init)
    }
    let create = #"{"id":"desk","from":"debian-13","graphics":true}"#
    #expect(run("POST", "/v1/vms", create) == 200)
    #expect(try args().contains("--graphics"))
    #expect(run("POST", "/v1/vms/desk/check-replacement", create) == 200)
    #expect(try args().contains("--graphics"))
    #expect(run("PATCH", "/v1/vms/desk", #"{"graphics":false}"#) == 200)
    #expect(try args().suffix(2) == ["--graphics", "off"])
    #expect(run("PATCH", "/v1/vms/desk", #"{"graphics":"false"}"#) == 400)
}
