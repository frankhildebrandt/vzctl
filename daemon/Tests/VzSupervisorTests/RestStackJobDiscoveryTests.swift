import Foundation
import Synchronization
import Testing
@testable import VzSupervisor

@Test func stackRecoveryForwardsOnlyValidJournalIDs() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let worker = root.appendingPathComponent("worker")
    try """
    #!/bin/sh
    printf '%s\\n' "$@" > "$VZCTL_STATE_DIR/args"
    echo '{"status":"ok","exit_code":0}'
    """.write(to: worker, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
    let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
    try database.upsertStack(.init(id: "s1", path: root.path, name: "test", openedAt: ""))
    let runner = RestJobRunner(stateDirectory: root, vzctlPath: worker.path)
    defer { runner.shutdown() }
    let router = RestRouter(jobs: runner, database: database, stateDirectory: root)
    func post(_ body: String, kind: String = "apply") -> RestHTTPResponse {
        router.handle(.init(method: "POST", path: "/v1/stacks/s1/\(kind)", query: [:], headers: [:], body: Data(body.utf8)))
    }
    for invalid in [
        "{", "[]", #"{"journalId":"j1"}"#, #"{"resume":false,"journalId":"j1"}"#,
        #"{"resume":true,"abort":true}"#, #"{"resume":"true"}"#, #"{"abort":null}"#,
        #"{"resume":true,"journalId":null}"#, #"{"abort":true,"journalId":42}"#,
        #"{"resume":true,"journalID":"j1"}"#, #"{"abort":true,"journal_id":"j1"}"#,
        #"{"resume":true,"journalId":""}"#, #"{"abort":true,"journalId":"  "}"#,
        #"{"resume":true,"journalId":"--force"}"#, #"{"abort":true,"journalId":"j1\u0000suffix"}"#,
    ] {
        #expect(post(invalid).status == 400)
        #expect(post(invalid, kind: "recover").status == 400)
    }
    for missingID in ["", "{}", #"{"resume":true}"#, #"{"abort":true}"#] {
        #expect(post(missingID, kind: "recover").status == 400)
    }
    for kind in ["up", "down"] {
        #expect(post(#"{"resume":true,"journalId":"j1"}"#, kind: kind).status == 400)
    }
    #expect(runner.recentJobs() == .object(["jobs": .array([])]))
    for operation in ["resume", "abort"] {
        let response = post(#"{"\#(operation)":true,"journalId":"journal-42"}"#, kind: "recover")
        #expect(response.status == 202)
        let id = try #require(JSONDecoder().decode([String: String].self, from: response.body)["jobId"])
        let deadline = Date().addingTimeInterval(4)
        while runner.get(id)?.status != .succeeded, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        #expect(runner.get(id)?.status == .succeeded)
        #expect(runner.get(id)?.stack?.operation == operation)
        let args = try String(contentsOf: root.appendingPathComponent("args"), encoding: .utf8)
        #expect(args.split(separator: "\n").suffix(3) == ["--\(operation)", "--journal-id", "journal-42"])
    }
}

@Test func activeStackJobIsProjectScopedUncachedAndAtomicallyAdmitted() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let worker = root.appendingPathComponent("worker")
    try """
    #!/bin/sh
    case "$1" in
      apply|down|image) while [ ! -e "$VZCTL_STATE_DIR/release" ]; do sleep 0.05; done ;;
    esac
    echo '{"status":"ok","exit_code":0}'
    """.write(to: worker, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
    let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
    let runner = RestJobRunner(stateDirectory: root, vzctlPath: worker.path)
    defer { runner.shutdown() }
    let router = RestRouter(jobs: runner, database: database, stateDirectory: root)
    let first = StackRegistryRecord(id: "group/one", path: root.appendingPathComponent("one").path, name: "same", openedAt: "")
    let second = StackRegistryRecord(id: "other", path: root.appendingPathComponent("two").path, name: "same", openedAt: "")
    let third = StackRegistryRecord(id: "third", path: root.appendingPathComponent("three").path, name: "same", openedAt: "")
    for entry in [first, second, third] { try database.upsertStack(entry) }
    @Sendable func request(_ method: String, _ path: String, _ payload: String = "") -> RestHTTPResponse {
        router.handle(.init(method: method, path: path, query: [:], headers: [:], body: Data(payload.utf8)))
    }
    func status(_ encoded: String) throws -> [String: Any]? {
        let response = request("GET", "/v1/stacks/" + encoded + "/status")
        #expect(response.status == 200)
        let root = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        #expect(root.keys.contains("activeJob"))
        return root["activeJob"] as? [String: Any]
    }
    #expect(try status("group%2Fone") == nil)
    let results = Mutex<[RestHTTPResponse]>([])
    DispatchQueue.concurrentPerform(iterations: 2) { _ in
        let result = request("POST", "/v1/stacks/group%2Fone/apply", #"{"resume":true}"#)
        results.withLock { $0.append(result) }
    }
    #expect(results.withLock { $0.map(\.status).sorted() } == [202,409])
    let accepted = try #require(results.withLock { $0.first { $0.status == 202 } })
    let jobID = try #require(JSONDecoder().decode([String:String].self, from: accepted.body)["jobId"])
    #expect(request("POST", "/v1/stacks/other/down", #"{"purge":true}"#).status == 202)
    _ = try runner.start(kind: "image.bake", arguments: ["image"])
    #expect(try status("third") == nil)
    let a = try #require(try status("group%2Fone"))
    #expect(a["jobId"] as? String == jobID && a["projectId"] as? String == first.id)
    let registration = try #require(try database.getStack(id: first.id)?.registrationID)
    #expect(a["registrationId"] as? String == registration)
    #expect(a["projectPath"] as? String == first.path && a["operation"] as? String == "resume")
    let b = try #require(try status("other"))
    #expect(b["jobId"] as? String != jobID && b["projectPath"] as? String == second.path && b["operation"] as? String == "purge")
    let otherPath = root.appendingPathComponent("rebound").path
    try database.upsertStack(.init(id: first.id, path: otherPath, name: first.name, openedAt: ""))
    #expect(try status("group%2Fone") == nil)
    try database.upsertStack(first)
    #expect(try status("group%2Fone") == nil)
    try Data().write(to: root.appendingPathComponent("release"))
    let deadline = Date().addingTimeInterval(4)
    while runner.get(jobID)?.status != .succeeded, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    #expect(runner.get(jobID)?.status == .succeeded)
    #expect(try status("group%2Fone") == nil)
}
