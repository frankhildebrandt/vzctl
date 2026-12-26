import Foundation
import Testing
@testable import VzSupervisor

@Test(.enabled(if: ProcessInfo.processInfo.environment["VZCTL_TEST_CLI"] != nil))
func vmDeleteChecksTheConfirmedInstanceThroughTheRealCLI() throws {
    let cli = try #require(ProcessInfo.processInfo.environment["VZCTL_TEST_CLI"])
    let root = URL(fileURLWithPath: "/tmp/vzdel-\(UUID().uuidString.prefix(8))")
    let bundle = root.appendingPathComponent("vms/lab/desk")
    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let manifest = #"{"managed-by":"vzctl","vm_id":"lab/desk","identity":{"instance_id":"new+id/&force=1"}}"#
    try manifest.write(to: bundle.appendingPathComponent("vm.json"), atomically: true, encoding: .utf8)
    let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
    let router = RestRouter(jobs: RestJobRunner(stateDirectory: root, vzctlPath: cli),
                            database: database, stateDirectory: root)
    func delete(_ suffix: String) throws -> RestHTTPResponse {
        let raw = Data("DELETE /v1/vms/lab%2Fdesk\(suffix) HTTP/1.1\r\nHost: local\r\n\r\n".utf8)
        return router.handle(try #require(RestHTTP.parseRequest(from: raw)))
    }
    func exitCode(_ suffix: String) throws -> Int {
        let response = try delete(suffix)
        #expect(response.status == 200)
        let envelope = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        #expect(envelope["command"] as? String == "vm.delete")
        return try #require(envelope["exit_code"] as? Int)
    }

    for query in ["", "?force=1", "?instance_id=", "?instance_id=%20", "?instance_id=--force", "?instance_id=a%00b"] {
        #expect(try delete("/instance" + query).status == 400)
    }
    #expect(try delete("?instance_id=old&force=1").status == 400)
    #expect(try delete("/instance/extra?instance_id=new").status == 404)
    #expect(try exitCode("/instance?instance_id=old&force=1") == 3)
    #expect(FileManager.default.fileExists(atPath: bundle.path))
    // The test state has no supervisor socket, so only explicit force can succeed.
    let current = "/instance?instance_id=new%2Bid%2F%26force%3D1"
    #expect(try exitCode(current) == 10)
    #expect(FileManager.default.fileExists(atPath: bundle.path))
    #expect(try exitCode(current + "&force=true") == 0)
    #expect(!FileManager.default.fileExists(atPath: bundle.path))
    #expect(try exitCode("?force=1") == 0) // Ordinary cleanup can still purge orphans.
}
