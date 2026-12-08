import Foundation
import Testing
import VzDaemonKit
@testable import VzSupervisor

struct RestStackSourcesTests {
    private let hash = String(repeating: "ab", count: 32)

    /// Router with one registered stack `s1`, a fake CLI and a live-wired watcher.
    private func withRouter(watcher enabled: Bool = true, _ body: (RestRouter, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("vzctl")
        try """
        #!/bin/sh
        printf '%s\\n' "$@" > "$(dirname "$0")/argv"
        echo '{"status":"ok","result":"up_to_date","sources":[],"summary":{}}'
        """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
        try database.upsertStack(StackRegistryRecord(id: "s1", path: root.path, name: "lab", openedAt: "x"))
        let jobs = RestJobRunner(stateDirectory: root, vzctlPath: cli.path)
        let router = RestRouter(jobs: jobs, database: database, stateDirectory: root)
        if enabled {
            router.sourceWatcher = SourceWatcher(
                backend: .live(database: database, jobs: jobs, stateDirectory: root)
            ) { _, _ in }
        }
        try body(router, root)
    }

    private func call(_ router: RestRouter, _ method: String, _ path: String, _ body: String = "") -> RestHTTPResponse {
        router.handle(RestHTTPRequest(method: method, path: "/v1/stacks/s1/sources" + path,
                                      query: [:], headers: [:], body: Data(body.utf8)))
    }

    private func object(_ response: RestHTTPResponse) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    @Test func routesAnswer503WithoutWatcher() throws {
        try withRouter(watcher: false) { router, _ throws in
            #expect(call(router, "GET", "").status == 503)
        }
    }

    @Test func snapshotStartsWithSafeDefaults() throws {
        try withRouter { router, _ throws in
            let response = call(router, "GET", "")
            #expect(response.status == 200)
            let body = try object(response)
            #expect(body["autoApply"] as? Bool == false)
            #expect(body["pausedUntil"] is NSNull)
            #expect(body["pending"] is NSNull)
            #expect(body["activeJob"] is NSNull)
        }
    }

    @Test func settingsAreValidatedAndPersisted() throws {
        try withRouter { router, _ throws in
            let saved = call(router, "PUT", "/settings", #"{"autoApply":true,"pausedUntil":"forever","trustedHooksHash":"\#(hash)"}"#)
            #expect(saved.status == 200)
            let body = try object(saved)
            #expect(body["autoApply"] as? Bool == true)
            #expect(body["pausedUntil"] is String)
            #expect(body["trustedHooksHash"] as? String == hash)

            let resumed = try object(call(router, "PUT", "/settings", #"{"pausedUntil":null}"#))
            #expect(resumed["pausedUntil"] is NSNull)
            #expect(resumed["autoApply"] as? Bool == true)

            for bad in [#"{"auto":true}"#, #"{"autoApply":"yes"}"#, #"{"trustedHooksHash":"xyz"}"#, #"{"pausedUntil":"tomorrow"}"#] {
                #expect(call(router, "PUT", "/settings", bad).status == 400, Comment(rawValue: bad))
            }
        }
    }

    @Test func confirmedUpdateTrustsShownHooksAndPassesThem() throws {
        try withRouter { router, root throws in
            let response = call(router, "POST", "/update", #"{"confirm":true,"trustHooks":"\#(hash)"}"#)
            #expect(response.status == 202)
            let job = try #require(try object(response)["jobId"] as? String)
            let until = Date().addingTimeInterval(20)
            while ![.succeeded, .failed].contains(router.jobs.get(job)?.status) && Date() < until {
                Thread.sleep(forTimeInterval: 0.01)
            }
            let finished = router.jobs.get(job)
            #expect(finished?.status == .succeeded, Comment(rawValue: "\(String(describing: finished?.status)) \(finished?.error ?? "")"))
            let argv = try String(contentsOf: root.appendingPathComponent("argv"), encoding: .utf8)
            #expect(argv.contains("--confirm\n"))
            #expect(argv.contains("--trusted-hooks\n\(hash)\n"))
            #expect(try router.database.stackSourcesSettings(stackID: "s1").trustedHooksHash == hash)
            #expect(call(router, "POST", "/update", #"{"trustHooks":"nope"}"#).status == 400)
        }
    }

    @Test func fetchIsQueuedAndUnknownRoutesAre404() throws {
        try withRouter { router, _ throws in
            #expect(call(router, "POST", "/fetch").status == 204)
            #expect(call(router, "POST", "/rebase").status == 404)
        }
    }

    @Test func removingTheStackDropsItsSourceSettings() throws {
        try withRouter { router, _ throws in
            _ = call(router, "PUT", "/settings", #"{"autoApply":true}"#)
            let deleted = router.handle(RestHTTPRequest(method: "DELETE", path: "/v1/stacks/s1",
                                                        query: [:], headers: [:], body: Data()))
            #expect(deleted.status == 204)
            #expect(try router.database.stackSourcesSettings(stackID: "s1") == StackSourcesSettings())
        }
    }
}
