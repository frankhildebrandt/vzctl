import Foundation
import Testing
import VzDaemonKit
@testable import VzSupervisor

/// JSON numbers are doubles; out-of-range values must become a 400, not a trap.
struct RestRequestNumbersTests {
    private func withRouter(_ body: (RestRouter) throws -> Void) throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("vznum-\(UUID())")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let database = try StateDatabase(path: state.appendingPathComponent("state.sqlite").path)
        let jobs = RestJobRunner(stateDirectory: state, vzctlPath: "/usr/bin/false")
        try body(RestRouter(jobs: jobs, database: database, stateDirectory: state))
    }

    @Test(arguments: [#""cpus":1e300"#, #""cpus":1.5"#, #""diskGib":-1e300"#, #""dataDiskGib":1e19"#])
    func vmCreateRejectsNumbersThatAreNotIntegers(field: String) throws {
        try withRouter { router in
            let response = router.handle(RestHTTPRequest(
                method: "POST", path: "/v1/vms", query: [:], headers: [:],
                body: Data(#"{"id":"demo/web","from":"ubuntu",\#(field)}"#.utf8)
            ))
            #expect(response.status == 400)
        }
    }

    @Test func optionalIntegersIgnoreOutOfRangeNumbers() throws {
        try withRouter { router in
            #expect(router.optionalInt(.number(1e300)) == nil)
            #expect(router.optionalInt(.number(25)) == 25)
            #expect(router.optionalInt(.string("25")) == 25)
        }
    }

    @Test func guestServicePathKeepsReservedCharactersInsideValues() throws {
        try withRouter { router in
            #expect(router.guestServicePath(rest: ["api", "logs"], query: ["q": "a&b=c+d", "since": "2026-01-01T00:00:00Z"])
                == "/api/logs?q=a%26b%3Dc%2Bd&since=2026-01-01T00%3A00%3A00Z")
        }
    }
}

struct SupervisorRPCNumbersTests {
    @Test func hugeNumbersInRPCParamsAreRejectedOrDefaulted() throws {
        let state = URL(fileURLWithPath: "/tmp/vznum-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let server = try SupervisorServer(stateDirectory: state)
        defer { server.stop() }
        #expect(server.agentProxyTimeoutSeconds(from: ["timeout_ms": .number(1e300)]) == 35)
        #expect(server.agentProxyTimeoutSeconds(from: ["timeout_ms": .number(120_000)]) == 125)
        #expect(HelperRecord(params: .object([
            "vm_id": .string("demo/web"), "state": .string("running"),
            "pid": .number(Double(Int.max)), "bundle": .string("/tmp/b"),
        ])) == nil)
    }
}
