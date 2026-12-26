import Foundation
import Synchronization
import Testing
import VzDaemonKit
@testable import VzSupervisor

private let purgeDigest = String(repeating: "a", count: 64)

@Test func purgeJournalAcceptsOnlyAnOpaqueBindingOnDown() throws {
    let root = URL(fileURLWithPath: "/tmp/vzpj-\(UUID().uuidString.prefix(10))")
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try SupervisorServer(stateDirectory: root)
    defer { server.stop() }
    let binding: JSONValue = .object(["scope": .string(purgeDigest), "targets": .array([.string(purgeDigest)])])
    func begin(_ value: JSONValue, mode: String = "down", purge: Bool = true) -> JSONRPCResponse {
        server.dispatchRPC(method: "stack.begin", params: .object([
            "stack_id": .string("shop:front"), "mode": .string(mode), "holder": .string("test:42"),
            "desired_hash": .string("abc"), "purge": .bool(purge), "purge_plan": value
        ]))
    }
    #expect(begin(binding, mode: "apply").error?.code == -32602)
    #expect(begin(binding, purge: false).error?.code == -32602)
    for invalid: JSONValue in [
        .null, .object([:]), .object(["scope": .string(""), "targets": .array([])]),
        .object(["scope": .string(purgeDigest), "targets": .array([.string("raw manifest")])]),
        .object(["scope": .string(purgeDigest), "targets": .array([]), "extra": .string("secret")])
    ] {
        #expect(begin(invalid).error?.code == -32602)
    }
    #expect(try server.database.stackState(stackID: "shop:front").journal == nil)
    #expect(begin(binding).error == nil)
    let payload = try #require(server.database.stackState(stackID: "shop:front").journal?.payload)
    let json = try JSONDecoder().decode([String: JSONValue].self, from: Data(payload.utf8))
    #expect(json["purge_plan"] == binding)
}

@Test func purgeRESTRejectsMissingIDsAndAmbiguousDownWithoutStartingAJob() throws {
    let root = URL(fileURLWithPath: "/tmp/vzpr-\(UUID().uuidString.prefix(10))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
    try db.upsertStack(.init(id: "s", path: root.path, name: "test", openedAt: ""))
    let jobs = RestJobRunner(stateDirectory: root, vzctlPath: root.appendingPathComponent("no-worker").path)
    defer { jobs.shutdown() }
    let router = RestRouter(jobs: jobs, database: db, stateDirectory: root)
    func post(_ route: String, _ body: String, query: [String: String] = [:]) -> Int {
        router.handle(.init(method: "POST", path: "/v1/stacks/s/\(route)", query: query,
                            headers: [:], body: Data(body.utf8))).status
    }
    for body in ["", "{}", "{", "[]", #"{"purge":true}"#, #"{"planId":false}"#, #"{"planId":null}"#,
                 #"{"planID":"\#(purgeDigest)"}"#, #"{"planId":"\#(purgeDigest)","force":true}"#,
                 #"{"planId":"\#(purgeDigest.uppercased())"}"#, #"{"planId":"--force"}"#] {
        #expect(post("purge", body) == 400)
    }
    #expect(post("down", #"{"purge":true,"dryRun":true}"#) == 400)
    #expect(post("down", #"{"purge":true,"planId":"\#(purgeDigest)"}"#) == 400)
    #expect(post("down", #"{"purge":true}"#, query: ["dryRun": "true"]) == 400)
    #expect(post("purge-plan", "") == 404)
    #expect(jobs.recentJobs() == .object(["jobs": .array([])]))
}

// Real CLI, REST job runner, apply database and inventory RPCs. The isolated
// socket acknowledges mutations without running helpers, edge or vmnet.
@Test(.enabled(if: ProcessInfo.processInfo.environment["VZCTL_TEST_CLI"] != nil))
func confirmedPurgeUsesTheReviewedCLIPlanAndRejectsAnInstanceSwap() throws {
    let cli = try #require(ProcessInfo.processInfo.environment["VZCTL_TEST_CLI"])
    let root = URL(fileURLWithPath: "/private/tmp/vzpp-\(UUID().uuidString.prefix(10))")
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try SupervisorServer(stateDirectory: root)
    defer { server.stop() }
    let mutations = Mutex<[String]>([])
    let socket = UDSJSONRPCServer(socketPath: server.socketPath) { line, _ in
        guard let rpc = try? JSONRPCFraming.decode(JSONRPCRequest.self, from: line) else { return .none }
        switch rpc.method {
        case "stack.inspect", "vm.list", "net.list", "port.list", "events.subscribe": break
        default: mutations.withLock { $0.append(rpc.method) }
        }
        if let result = server.handleApplyRPC(rpc) { return .respond(result) }
        if rpc.method == "vm.list", let result = server.handleVMRPC(rpc) { return .respond(result) }
        if rpc.method == "net.list", let result = server.handleNetworkRPC(rpc) { return .respond(result) }
        if rpc.method == "port.list", let result = server.handleEdgeRPC(rpc) { return .respond(result) }
        return .respond(JSONRPCResponse(result: .object([:]), id: rpc.id ?? .null))
    }
    try socket.start()
    defer { socket.stop() }
    let jobs = RestJobRunner(stateDirectory: root, vzctlPath: cli)
    defer { jobs.shutdown() }
    let db = server.database
    let router = RestRouter(jobs: jobs, database: db, stateDirectory: root)
    let project = root.appendingPathComponent("stack")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let config = project.appendingPathComponent("hypernetwork.config.yaml")
    try """
    apiVersion: hypernetwork/v1
    kind: Environment
    metadata: { name: front }
    spec:
      project: shop
      domain: shop.vz.test
      dns: { enabled: true, hostResolver: false, hostListen: "127.0.0.1:15353", forward: { enabled: true, upstream: system } }
      images: { base: { from: ubuntu-latest, role: base } }
      networks: { lan: { cidr: 10.90.0.0/24, mode: shared } }
      routes: []
      policies: []
      vms:
        web: { from: base, disk: 4G, networks: [{ name: lan, ip: 10.90.0.10 }] }
    """.write(to: config, atomically: true, encoding: .utf8)
    try db.upsertStack(.init(id: "group/site", path: project.path, name: "test", openedAt: ""))
    let registration = try #require(try db.getStack(id: "group/site")?.registrationID)
    let stack = "shop:front"
    let holder = "test:\(ProcessInfo.processInfo.processIdentifier)"
    let journal = try db.beginApply(stackID: stack, holder: holder, desiredHash: "v1", payload: "{}", resume: false)
    try db.finishApply(id: journal.id, stackID: stack, holder: holder, resourcesJSON: """
        [{"kind":"vm","name":"shop/web","labels":{"managed-by":"vzctl","project":"shop"},"state":"stopped"}]
        """)
    let bundle = root.appendingPathComponent("vms/shop/web")
    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    try Data("test".utf8).write(to: bundle.appendingPathComponent("disk.raw"))
    func manifest(_ instance: String) throws {
        let json = #"{"managed-by":"vzctl","vm_id":"shop/web","identity":{"instance_id":"\#(instance)"}}"#
        try json.write(to: bundle.appendingPathComponent("vm.json"), atomically: true, encoding: .utf8)
    }
    func preview() throws -> String {
        let response = router.handle(.init(method: "GET", path: "/v1/stacks/group%2Fsite/purge-plan",
                                           query: [:], headers: [:], body: Data()))
        #expect(response.status == 200)
        let plan = try JSONDecoder().decode([String: JSONValue].self, from: response.body)
        #expect(plan["dry_run"] == .bool(true))
        #expect(plan["executable"] == .bool(true))
        #expect(plan["stack_id"] == .string(stack))
        return try #require(plan["plan_id"]?.stringValue)
    }
    func submit(_ token: String) throws -> RestJob {
        let response = router.handle(.init(method: "POST", path: "/v1/stacks/group%2Fsite/purge",
                                           query: [:], headers: [:], body: Data(#"{"planId":"\#(token)"}"#.utf8)))
        #expect(response.status == 202)
        let id = try #require(JSONDecoder().decode([String: String].self, from: response.body)["jobId"])
        let deadline = Date().addingTimeInterval(10)
        while let job = jobs.get(id), [.queued, .running].contains(job.status), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        let job = try #require(jobs.get(id))
        #expect(job.kind == "stack.down" && job.stack?.operation == "purge")
        #expect(job.stack?.projectID == "group/site")
        #expect(job.stack?.projectPath == project.path)
        #expect(job.stack?.registrationID == registration)
        return job
    }
    try manifest("original")
    let token = try preview()
    #expect(jobs.recentJobs() == .object(["jobs": .array([])]))
    #expect(try db.stackState(stackID: stack).lease == nil)
    #expect(try db.stackState(stackID: stack).journal == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: project.path) == [config.lastPathComponent])
    try manifest("replacement")
    let stale = try submit(token)
    #expect(stale.status == .failed)
    #expect(stale.result?.objectFields?["exit_code"] == .number(3))
    #expect(mutations.withLock { $0.isEmpty })
    #expect(FileManager.default.fileExists(atPath: bundle.path))
    let revised = try preview()
    #expect(revised != token)
    let accepted = try submit(revised)
    #expect(accepted.status == .succeeded, "\(accepted.error ?? "")")
    #expect(accepted.result?.objectFields?["plan_id"] == .string(revised))
    #expect(!FileManager.default.fileExists(atPath: bundle.path))
    #expect(try db.stackState(stackID: stack).resources.isEmpty)
    #expect(try db.listStacks().map(\.id) == ["group/site"])
}
