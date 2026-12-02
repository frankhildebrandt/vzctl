import Darwin
import Foundation
import Synchronization
import Testing
import VzDaemonKit
@testable import VzSupervisor

struct RestStackFilesTests {
    private func router(for root: URL) throws -> RestRouter {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
        try database.upsertStack(StackRegistryRecord(id: "test", path: root.path, name: "test", openedAt: ""))
        return RestRouter(jobs: RestJobRunner(stateDirectory: root, vzctlPath: "/usr/bin/false"),
                          database: database, stateDirectory: root)
    }

    @Test func missingDiagramIs404ButInvalidFileIsNotHidden() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let router = try router(for: root)
        let request = RestHTTPRequest(
            method: "GET", path: "/v1/stacks/test/diagram",
            query: [:], headers: [:], body: Data()
        )
        #expect(router.handle(request).status == 404)
        let diagram = RestStackStore.diagramURL(for: root.path)
        try FileManager.default.createDirectory(at: diagram.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0xff, 0xfe, 0xff]).write(to: diagram)
        #expect(router.handle(request).status == 500)
        try "{}".write(to: diagram, atomically: true, encoding: .utf8)
        #expect(router.handle(request).status == 200)
    }

    @Test(arguments: ["config", "diagram"]) func simultaneousConditionalWriters(file: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let router = try router(for: root)
        let path = "/v1/stacks/test/" + file
        let config = file == "config"
        let url = config ? RestStackStore.configURL(for: root.path) : RestStackStore.diagramURL(for: root.path)
        let source = Data("# original\n".utf8)
        if config { try source.write(to: url) }
        let get = RestHTTPRequest(method: "GET", path: path, query: [:], headers: [:], body: Data())
        let loaded = router.handle(get)
        let revision = config ? RestStackStore.revision(source) : "missing"
        if config {
            #expect(loaded.headers["ETag"] == "\"\(revision)\"")
            #expect(loaded.body == source)
        } else {
            #expect(loaded.status == 404)
        }
        let first = RestHTTPRequest(method: "PUT", path: path + "/if-current", query: ["revision": revision],
                                    headers: [:], body: Data("first".utf8))
        var second = first
        second.body = Data("second".utf8)
        async let a = router.handle(first)
        async let b = router.handle(second)
        let (one, two) = await (a, b)
        #expect([one.status, two.status].sorted() == [200, 409])
        let winner = one.status == 200 ? first : second
        let loser = one.status == 200 ? second : first
        #expect(try Data(contentsOf: url) == winner.body)
        let inode = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
        // Discard the first ACK. Exact replay succeeds without replacing even the inode.
        #expect(router.handle(winner).status == 200)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber == inode)
        #expect(router.handle(loser).status == 409)
        var malformed = loser
        malformed.query = [:]
        #expect(router.handle(malformed).status == 400)
        // Unconditional v1 clients keep their content envelope and use the same lock.
        var legacy = loser
        legacy.path = path
        legacy.body = Data(#"{"content":"legacy edit"}"#.utf8)
        #expect(router.handle(legacy).status == 200)
        #expect(router.handle(winner).status == 409)
        #expect(try Data(contentsOf: url) == Data("legacy edit".utf8))
    }

    @Test func conditionalWriteSharesResolvedCLILock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let router = try router(for: root)
        let target = root.appendingPathComponent("authored.yaml")
        let config = RestStackStore.configURL(for: root.path)
        let original = Data("e\u{301}\n".utf8)
        try original.write(to: target)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: target)
        let fd = open(root.appendingPathComponent(".authored.yaml.lock").path, O_CREAT | O_RDWR, 0o644)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX) == 0)
        let request = RestHTTPRequest(method: "PUT", path: "/v1/stacks/test/config/if-current",
                                      query: ["revision": RestStackStore.revision(original)], headers: [:], body: Data("mine".utf8))
        // The real CLI and REST worker have independent threads. A blocking
        // flock retry must not monopolize the executor that releases the lock.
        let started = DispatchSemaphore(value: 0)
        let status = Mutex<Int?>(nil)
        let pending = DispatchWorkItem {
            started.signal()
            let response = router.handle(request)
            status.withLock { $0 = response.status }
        }
        DispatchQueue.global().async(execute: pending)
        try #require(started.wait(timeout: .now() + 5) == .success)
        #expect(pending.wait(timeout: .now() + .milliseconds(120)) == .timedOut)
        #expect(try Data(contentsOf: target) == original)
        try Data("é\n".utf8).write(to: target, options: .atomic)
        try #require(flock(fd, LOCK_UN) == 0)
        try #require(pending.wait(timeout: .now() + 5) == .success)
        #expect(status.withLock { $0 } == 409)
        #expect(try Data(contentsOf: config) == Data("é\n".utf8))
        #expect(try config.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    }
}
