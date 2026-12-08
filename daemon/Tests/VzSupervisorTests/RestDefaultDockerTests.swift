import Foundation
import Testing
@testable import VzSupervisor

struct RestDefaultDockerTests {
    /// A router whose CLI is `cli`, in a fresh state dir that `body` may use.
    private func withRouter(cli: String? = nil, _ body: (RestRouter, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = try cli ?? fakeCLI(in: root)
        let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
        try body(RestRouter(jobs: RestJobRunner(stateDirectory: root, vzctlPath: path),
                            database: database, stateDirectory: root), root)
    }

    /// Records argv and stdin next to itself and prints an ok envelope.
    private func fakeCLI(in root: URL) throws -> String {
        let cli = root.appendingPathComponent("vzctl")
        try """
        #!/bin/sh
        printf '%s\\n' "$@" > "$(dirname "$0")/argv"
        cat > "$(dirname "$0")/stdin"
        echo '{"status":"ok","summary":{}}'
        """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        return cli.path
    }

    private func call(_ router: RestRouter, _ method: String, _ body: String = "",
                      path: String = "/v1/docker/default/config") -> RestHTTPResponse {
        router.handle(RestHTTPRequest(method: method, path: path,
                                      query: [:], headers: [:], body: Data(body.utf8)))
    }

    private func object(_ response: RestHTTPResponse) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    /// Waits until the fake CLI has recorded `argv` (jobs run in the background).
    private func awaitArgv(_ root: URL, _ expected: String) throws {
        let file = root.appendingPathComponent("argv")
        let until = Date().addingTimeInterval(5)
        while (try? String(contentsOf: file, encoding: .utf8)) != expected && Date() < until {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect((try? String(contentsOf: file, encoding: .utf8)) == expected)
    }

    private func awaitFinished(_ router: RestRouter, _ job: String) throws {
        let until = Date().addingTimeInterval(5)
        func done() -> Bool { [.succeeded, .failed].contains(router.jobs.get(job)?.status) }
        while !done() && Date() < until { Thread.sleep(forTimeInterval: 0.01) }
        #expect(done())
    }

    @Test func statusAddsTheControllersLastRun() throws {
        try withRouter { router, root in
            let path = "/v1/docker/default"
            let first = try object(call(router, "GET", path: path))
            #expect((first["summary"] as? [String: Any])?["controller"] is NSNull)
            try awaitArgv(root, "docker\ndefault\nstatus\n--format\njson\n")
            try Data(#"{"lastStatus":{"state":"stopped"}}"#.utf8)
                .write(to: root.appendingPathComponent(DefaultDockerController.statusFile))
            let second = try object(call(router, "GET", path: path))
            let controller = (second["summary"] as? [String: Any])?["controller"] as? [String: Any]
            #expect((controller?["lastStatus"] as? [String: Any])?["state"] as? String == "stopped")
            #expect(call(router, "DELETE", path: path).status == 405)
        }
    }

    @Test func lifecycleActionsStartJobs() throws {
        try withRouter { router, root in
            let ensure = call(router, "POST", path: "/v1/docker/default/ensure")
            #expect(ensure.status == 202)
            let job = try #require(try object(ensure)["jobId"] as? String)
            #expect(call(router, "POST", path: "/v1/docker/default/stop").status == 409,
                     "one default VM job at a time")
            try awaitArgv(root, "docker\ndefault\nensure\n--format\njson\n")
            try awaitFinished(router, job)
            #expect(call(router, "POST", #"{"now":true,"dryRun":true}"#,
                         path: "/v1/docker/default/maintain").status == 202)
            try awaitArgv(root, "docker\ndefault\nmaintain\n--now\n--dry-run\n--format\njson\n")
            #expect(call(router, "GET", path: "/v1/docker/default/stop").status == 405)
            #expect(call(router, "POST", path: "/v1/docker/default/delete").status == 404)
        }
    }

    @Test func configRoutesRunTheCLIWithTheBodyOnStdin() throws {
        try withRouter { router, root in
            func captured(_ name: String) throws -> String {
                try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
            }
            #expect(call(router, "GET").status == 200)
            let show = try captured("argv")
            #expect(show == "docker\ndefault\nconfig\nshow\n--format\njson\n")
            #expect(call(router, "PUT", #"{"idleStop":"0"}"#).status == 200)
            let (replace, stdin) = (try captured("argv"), try captured("stdin"))
            #expect(replace == "docker\ndefault\nconfig\nreplace\n--stdin\n--format\njson\n")
            #expect(stdin == #"{"idleStop":"0"}"#)
            #expect(call(router, "DELETE").status == 405)
        }
    }

    // Opt in with VZCTL_TEST_CLI=<built binary>: round trip through the real CLI.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VZCTL_TEST_CLI"] != nil))
    func configRoundTripsThroughTheRealCLI() throws {
        try withRouter(cli: ProcessInfo.processInfo.environment["VZCTL_TEST_CLI"]) { router, _ in
            func envelope(_ response: RestHTTPResponse) throws -> [String: Any] {
                #expect(response.status == 200)
                return try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
            }
            let put = try envelope(call(router, "PUT", #"{"memory":"8GiB"}"#))
            #expect(put["exit_code"] as? Int == 0)
            let shown = try envelope(call(router, "GET"))
            let settings = (shown["summary"] as? [String: Any])?["settings"] as? [String: Any]
            #expect(settings?["memory"] as? String == "8GiB")
            let invalid = try envelope(call(router, "PUT", #"{"memory":"lots"}"#))
            #expect(invalid["exit_code"] as? Int == 3)
        }
    }
}
