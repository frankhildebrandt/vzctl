import Foundation
import Testing
import VzDaemonKit
@testable import VzSupervisor

@Suite struct MCPRegistrationTests {
    private let root = URL(fileURLWithPath: "/tmp/vz339-\(UUID().uuidString.prefix(8))", isDirectory: true)

    @Test func registrationSurvivesReopeningAndMigrationButNeverReassignment() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("state.sqlite").path
        do {
            let legacy = try StateDatabase(path: path)
            try legacy.execute("""
                ALTER TABLE stacks DROP COLUMN registration_id;
                INSERT INTO stacks (id, path, name, opened_at) VALUES ('ui', '/first', 'name', 'then');
                PRAGMA user_version=4;
                """)
        }
        let database = try StateDatabase(path: path)
        let first = try #require(try database.getStack(id: "ui"))
        #expect(!first.registrationID.isEmpty)
        #expect(try database.listStacks().first?.registrationID == first.registrationID)
        let reopened = try database.upsertStack(.init(id: "ui", path: "/first", name: "new", openedAt: "now"))
        #expect(reopened.registrationID == first.registrationID)
        let changed = try database.upsertStack(.init(id: "ui", path: "/second", name: "new", openedAt: "now"))
        #expect(changed.registrationID != first.registrationID)
        let restored = try database.upsertStack(first)
        #expect(restored.registrationID != first.registrationID)
        try database.deleteStack(id: first.id)
        let successor = try database.upsertStack(restored)
        #expect(successor.registrationID != restored.registrationID)
        #expect(try StateDatabase(path: path).getStack(id: first.id)?.registrationID == successor.registrationID)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VZCTL_TEST_CLI"] != nil))
    func restrictedRESTTokenRoundTripThroughRealCLIAndPrivateRegistry() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
        let cli = root.appendingPathComponent("cli")
        try """
        #!/bin/sh
        export VZCTL_API_LISTEN="unix:$VZCTL_STATE_DIR/api.sock"
        exec "$VZCTL_TEST_CLI" "$@"
        """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let jobs = RestJobRunner(stateDirectory: root, vzctlPath: cli.path)
        let router = RestRouter(jobs: jobs, database: database, stateDirectory: root)
        let server = try RestServer(listenSpec: .unix(path: root.appendingPathComponent("api.sock").path), router: router)
        try server.start()
        defer { server.stop(); jobs.shutdown() }
        for (id, project) in [("team/one", "shop"), ("team/two", "staging")] {
            let directory = root.appendingPathComponent(project, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let yaml = """
            apiVersion: hypernetwork/v1
            kind: Environment
            metadata: {name: demo}
            spec:
              project: \(project)
              vms: {web: {}}
            """
            try yaml.write(to: RestStackStore.configURL(for: directory.path), atomically: true, encoding: .utf8)
            try database.upsertStack(.init(id: id, path: directory.path, name: "display", openedAt: "now"))
        }
        func request(_ method: String, _ body: String = "", suffix: String = "") throws -> JSONValue {
            let response = router.handle(.init(method: method, path: "/v1/mcp/tokens" + suffix,
                                               query: [:], headers: [:], body: Data(body.utf8)))
            try #require(response.status == 200)
            return try JSONDecoder().decode(JSONValue.self, from: response.body)
        }
        let unknown = try request("POST", #"{"name":"agent","scope":"read","stackId":"shop"}"#,
                                  suffix: "/restricted")
        #expect(unknown.objectFields?["status"] == .string("fail"))
        #expect(unknown.objectFields?["exit_code"]?.intValue == 3)
        #expect(unknown.objectFields?["token"] == nil)
        let issued = try request("POST", #"{"name":"agent","scope":"read","stackId":"team/one","ttlSeconds":60}"#,
                                 suffix: "/restricted")
        let token = try #require(issued.objectFields?["token"]?.objectFields)
        let id = try #require(token["id"]?.stringValue)
        let secret = try #require(token["secret"]?.stringValue)
        #expect(token["stack_id"] == .string("team/one"))
        #expect(token["project"] == .string("shop"))
        let created = try #require(token["created_unix"]?.intValue)
        #expect(token["expires_unix"]?.intValue == created + 60)
        let listed = try request("GET")
        let revoked = try request("DELETE", suffix: "/" + id)
        #expect(revoked.objectFields?["token"] == .object(["id": .string(id)]))
        #expect(try request("GET").objectFields?["tokens"] == .array([]))
        var metadata = token
        metadata.removeValue(forKey: "secret")
        #expect(listed.objectFields?["tokens"] == .array([.object(metadata)]))
        for value in [listed, revoked] {
            let text = try String(decoding: JSONEncoder().encode(value), as: UTF8.self)
            #expect(!text.contains(secret) && !text.contains("sha256"))
        }
    }
}
