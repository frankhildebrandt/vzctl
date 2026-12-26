import Foundation
import Synchronization
import Testing
@testable import SupervisorKit

private func api(_ fixture: WireFixture) throws -> SupervisorClient {
    SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
}

@Test func explicitFolderOpenPreservesRegistryAndRecoversAcceptedRegistration() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let first = root.appendingPathComponent("a/work")
    let second = root.appendingPathComponent("b/work")
    defer { try? fm.removeItem(at: root) }
    for folder in [first, second] {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("spec: {}\n".utf8).write(to: folder.appendingPathComponent("hypernetwork.config.yaml"))
    }
    let alias = root.appendingPathComponent("alias")
    try fm.createSymbolicLink(at: alias, withDestinationURL: first)
    let old = ["id": "work", "name": "work", "path": first.path]
    let registry = Mutex([old])
    let fixture = try WireFixture { request, _ in
        guard request.path == "/v1/stacks" else { return .http(404, "{}") }
        if request.method == "GET" {
            let rows = registry.withLock { $0 }
            let body = try! JSONEncoder().encode(["stacks": rows])
            return .http(200, String(decoding: body, as: UTF8.self))
        }
        guard request.method == "POST", let new = try? JSONDecoder().decode([String: String].self, from: request.body)
        else { return .http(400, "{}") }
        // Same primary-key upsert as the real supervisor, then a lost HTTP acknowledgment.
        registry.withLock { rows in rows.removeAll { $0["id"] == new["id"] }; rows.append(new) }
        return .close
    }
    defer { fixture.close() }
    let client = try api(fixture)
    #expect(try await client.openProject(folder: alias).id == "work")
    #expect(fixture.requests.map(\.method) == ["GET"])
    let registered = try await client.openProject(folder: second)
    #expect(registered.name == "work" && registered.id != "work")
    #expect(try await client.openProject(folder: second) == registered)
    #expect(registry.withLock { $0.count == 2 && $0.contains(old) })
    #expect(fixture.requests.filter { $0.method == "POST" }.count == 1)
}

@Test(arguments: [false, true])
func projectInventoryMergesDeclaredAndRuntimeVMs(rpcArray: Bool) async throws {
    let project = SupervisorProject(id: "registry-id", path: "/p", name: "Display")
    let rows = rpcArray
        ? #"[{"vm_id":"scope/a","state":"running","graphics":true},{"vm_id":"scope/extra","state":"stopped"},{"vm_id":"scope2/a","state":"running"}]"#
        : #"""
          {"vms":[{"id":"scope/a","state":"running","graphics":true,"storage":{"location":"internal","state":"available"}},
                  {"id":"scope/extra","state":"stopped","storage":{"location":"AAAA","volume":"SSD","state":"missing"}},
                  {"id":"scope2/a","state":"running"}]}
          """#
    let fixture = try WireFixture { request, _ in
        switch request.path {
        case "/v1/vms": .http(200, rows)
        case "/v1/stacks/registry-id/status":
            .http(200, """
            {"sections":{"stack":{"data":{"project":"scope","items":[
              {"id":"scope/a","name":"A","state":"stopped","storage":{"location":"AAAA","volume":"SSD","state":"missing"}},
              {"id":"scope/waiting","state":"missing","present":false},
              {"id":"scope/down","state":"stopped","present":true}
            ]}}}}
            """)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let client = try api(fixture)
    #expect(try await client.listVMs(project: nil).count == 3)
    #expect(fixture.requests.map(\.path) == ["/v1/vms"])
    let scoped = try await client.listVMs(project: project)
    #expect(scoped.map(\.id) == ["scope/a", "scope/down", "scope/extra", "scope/waiting"])
    #expect(scoped.first?.state == "running" && scoped.first?.name == "A")
    let missing = StoragePlace(location: "AAAA", volume: "SSD", state: .missing)
    #expect(scoped.first?.storage == (rpcArray ? missing : StoragePlace(location: "internal")))
    #expect(scoped.first { $0.id == "scope/extra" }?.storage == (rpcArray ? nil : missing))
    #expect(scoped.filter(\.graphics).map(\.id) == ["scope/a"])
    #expect(scoped.last?.present == false)
    #expect(scoped.first { $0.id == "scope/down" }?.present == rpcArray)
    #expect(fixture.requests.allSatisfy { $0.method == "GET" })
}

@Test(arguments: [false, true])
func legacyInventoryUsesOnlyAnUnambiguousScope(colliding: Bool) async throws {
    let base = #"{"id":"old","name":"demo","path":"/a/demo"}"#
    let second = colliding ? #",{"id":"other","name":"demo","path":"/b/demo"}"# : ""
    let fixture = try WireFixture { request, _ in
        switch request.path {
        case "/v1/stacks": .http(200, #"{"stacks":["# + base + second + "]}")
        case "/v1/vms": .http(200, #"[{"vm_id":"demo/web","state":"stopped"},{"vm_id":"demo2/web","state":"running"}]"#)
        default: .http(404, #"{"error":{"code":"not_found"}}"#)
        }
    }
    defer { fixture.close() }
    let client = try api(fixture)
    let project = SupervisorProject(id: "old", path: "/a/demo", name: "demo")
    if colliding {
        await #expect(throws: (any Error).self) { try await client.listVMs(project: project) }
    } else {
        #expect(try await client.listVMs(project: project).map(\.id) == ["demo/web"])
    }
    #expect(fixture.requests.allSatisfy { $0.method == "GET" })
}

@Test func guestAPIsPreserveEncodedPathsAndReadTheLogTailFromTheStream() async throws {
    let vmID = "scope/web"
    let source = "web/logs +%"
    let vm = "/v1/vms/scope%2Fweb"
    let logs = vm + "/guest-services/web%2Flogs%20%2B%25/api/logs"
    let row = #"{"index":3,"session":4,"text":"snapshot"}"#
    let fixture = try WireFixture { request, _ in
        switch request.path {
        case vm: .http(200, #"""
            {"vm":{"id":"scope/web","state":"running","roles":["docker"],"resources":{"cpus":2,"memory_mib":1024}},
             "networks":[{"ip":"10.1.0.4"}],"agent":{"state":"ready"}}
            """#)
        case vm + "/guest-services": .http(200, #"""
            {"services":[{"name":"web/logs +%","kind":"iwatch"},{"name":"ignored","kind":"http"}]}
            """#)
        case logs + "/sse?tail=400": .events([Data("""
            event: status
            data: {"process":"running"}

            event: line
            data: \(row)

            event: line
            data: {"index":4,"session":4,"text":"live"}

            event: done
            data: succeeded


            """.utf8)], idle: true)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let client = try api(fixture)
    let inspection = try await client.inspectVM(vmID)
    #expect(inspection.cpus == 2 && inspection.memoryMiB == 1024 && inspection.ips == ["10.1.0.4"])
    #expect(inspection.roles == ["docker"] && inspection.agentState == "ready")
    #expect(try await client.logSources(vmID: vmID).map(\.name) == [source])
    let received = Mutex<[GuestLogLine]>([])
    try await client.subscribeLogs(vmID: vmID, source: source) {
        received.withLock { $0 = [] }
    } onLine: { line in received.withLock { $0.append(line) } }
    #expect(received.withLock { $0.map(\.text) } == ["snapshot", "live"])
    #expect(received.withLock { $0.map(\.id) } == [.indexed(session: 4, index: 3), .indexed(session: 4, index: 4)])
    #expect(fixture.requests.allSatisfy { $0.method == "GET" })
}

@Test(arguments: ["invalidEventStream", "invalidLogEvent", "not_found"])
func guestLogDiagnosticsIdentifyTheFailedStageWithoutPayloads(reason: String) async throws {
    let path = "/v1/vms/scope%2Fweb/guest-services/app/api/logs"
    let fixture = try WireFixture { request, _ in
        switch request.path {
        case path + "/sse?tail=400":
            switch reason {
            case "invalidEventStream": return .http(200, "{}")
            case "not_found": return .http(404, "{}")
            default:
                return .events([Data("event: line\ndata: {\"private\":\"fixture-secret\"}\n\n".utf8)], idle: true)
            }
        default:
            return .http(500, "{}")
        }
    }
    defer { fixture.close() }
    let client = try api(fixture)
    do {
        try await client.subscribeLogs(vmID: "scope/web", source: "app", onOpen: {}, onLine: { _ in })
        Issue.record("The malformed stream succeeded")
    } catch {
        let issue = DiagnosticIssue(error)
        #expect(issue.reason == reason)
        #expect(issue.status == (reason == "not_found" ? 404 : nil))
        #expect(!NativeLanguage.enUS.description(of: issue).contains("fixture-secret"))
    }
}

@Test(arguments: [false, true])
func olderGuestLogsUseExclusiveCursorAndKeepSelectedRowFields(bareArray: Bool) async throws {
    let row = #"{"index":41,"session":2,"source":"app","level":"warn","ts":"12:30","text":"exact\ntext","fields":{"pid":"42"}}"#
    let fixture = try WireFixture { request, _ in
        guard request.path == "/v1/vms/other%2Fhost/guest-services/web%2Flogs%20%2B%25/api/logs?before=42&limit=100"
        else { return .http(404, "{}") }
        return .http(200, bareArray ? "[" + row + "]" : #"{"lines":["# + row + "]}")
    }
    defer { fixture.close() }
    let client = try api(fixture)
    let lines = try await client.olderLogLines(vmID: "other/host", source: "web/logs +%", before: 42)
    #expect(lines == [GuestLogLine(text: "exact\ntext", index: 41, session: 2, source: "app",
                                  level: "warn", ts: "12:30", fields: ["pid": "42"])])
    #expect(fixture.requests.map(\.method) == ["GET"])
}
