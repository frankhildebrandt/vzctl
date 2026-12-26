import Darwin
import Foundation
import Synchronization
import Testing
import VzDaemonKit
@testable import VzSupervisor

struct RestStackFilesTests {
    private func router(for root: URL, cli: String = "/usr/bin/false") throws -> RestRouter {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
        try database.upsertStack(StackRegistryRecord(id: "test", path: root.path, name: "test", openedAt: ""))
        return RestRouter(jobs: RestJobRunner(stateDirectory: root, vzctlPath: cli),
                          database: database, stateDirectory: root)
    }

    private func createStack(_ router: RestRouter, directory: URL, name: String, id: String? = nil) throws -> RestHTTPResponse {
        var body: [String: JSONValue] = ["path": .string(directory.path), "name": .string(name), "create": .bool(true)]
        if let id { body["id"] = .string(id) }
        return router.handle(RestHTTPRequest(method: "POST", path: "/v1/stacks", query: [:], headers: [:],
                                             body: try JSONEncoder().encode(body)))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VZCTL_TEST_CLI"] != nil))
    func createStackUsesValidatedCLIDefaultsAndKeepsRegistryID() throws {
        let cli = try #require(ProcessInfo.processInfo.environment["VZCTL_TEST_CLI"])
        let root = URL(fileURLWithPath: "/private/tmp/vz-stack-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let router = try router(for: root, cli: cli)
        let directory = root.appendingPathComponent("infra")
        let response = try createStack(router, directory: directory, name: "My Lab", id: "local")
        try #require(response.status == 201)
        let record = try JSONDecoder().decode([String: JSONValue].self, from: response.body)
        #expect(record["id"] == .string("local"))
        #expect(record["name"] == .string("My Lab"))
        #expect(try router.database.listStacks().map(\.id).sorted() == ["local", "test"])
        let validation = router.handle(RestHTTPRequest(method: "POST", path: "/v1/stacks/local/validate",
                                                        query: [:], headers: [:], body: Data()))
        #expect(validation.status == 200)
        let result = try JSONDecoder().decode([String: JSONValue].self, from: validation.body)
        #expect(result["status"] == .string("ok"))
        #expect(result["config"]?.objectFields?["project"] == .string("my-lab"))
        let yaml = try String(contentsOf: RestStackStore.configURL(for: directory.path), encoding: .utf8)
        #expect(yaml.contains("my-lab.vz.test"))
        #expect(yaml.contains("10.80.0.0/24"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VZCTL_TEST_CLI"] != nil))
    func createStackRejectsInvalidProjectsAndWriteFailuresBeforeRegistration() throws {
        let cli = try #require(ProcessInfo.processInfo.environment["VZCTL_TEST_CLI"])
        let root = URL(fileURLWithPath: "/private/tmp/vz-stack-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let router = try router(for: root, cli: cli)
        let directory = root.appendingPathComponent("infra")
        for (name, reason) in [("!!!", "invalid"), ("Default", "reserved")] {
            let response = try createStack(router, directory: directory, name: name)
            #expect(response.status == 400)
            let body = try JSONDecoder().decode([String: JSONValue].self, from: response.body)
            #expect(body["error"]?.objectFields?["message"]?.stringValue?.contains(reason) == true)
            #expect(!FileManager.default.fileExists(atPath: RestStackStore.configURL(for: directory.path).path))
        }
        let blocked = root.appendingPathComponent("blocked")
        let before = Data("existing file".utf8)
        try before.write(to: blocked)
        let response = try createStack(router, directory: blocked, name: "lab", id: "new")
        #expect(response.status == 400)
        #expect(try Data(contentsOf: blocked) == before)
        #expect(try router.database.listStacks().map(\.id) == ["test"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VZCTL_TEST_CLI"] != nil))
    func concurrentConfigCreationCannotBeOverwrittenOrRegistered() throws {
        let root = URL(fileURLWithPath: "/private/tmp/vz-stack-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let wrapper = root.appendingPathComponent("vzctl")
        let router = try router(for: root, cli: wrapper.path)
        let directory = root.appendingPathComponent("infra")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        // Simulate an editor saving after the REST check but before the CLI takes the lock.
        try """
        #!/bin/sh
        set -eu
        printf '%s\\n' "$@" > "$VZCTL_STATE_DIR/args"
        printf 'from editor' > "$VZCTL_STATE_DIR/infra/hypernetwork.config.yaml"
        exec "$VZCTL_TEST_CLI" "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let response = try createStack(router, directory: directory, name: "lab")
        #expect(response.status == 400)
        let args = try String(contentsOf: root.appendingPathComponent("args"), encoding: .utf8).split(separator: "\n")
        #expect(args.contains("--no-register"))
        #expect(!args.contains("--force"))
        #expect(try String(contentsOf: RestStackStore.configURL(for: directory.path), encoding: .utf8) == "from editor")
        #expect(try router.database.listStacks().map(\.id) == ["test"])
    }

    @Test func createStackRegistersReadOnlyConfigWithoutRunningTheCLI() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let router = try router(for: root)
        let directory = root.appendingPathComponent("existing")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let config = RestStackStore.configURL(for: directory.path)
        let original = Data("# user's existing project\n".utf8)
        try original.write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        let response = try createStack(router, directory: directory, name: "default")
        #expect(response.status == 201)
        #expect(try router.database.getStack(id: "existing")?.name == "default")
        #expect(try Data(contentsOf: config) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [config.lastPathComponent])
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
