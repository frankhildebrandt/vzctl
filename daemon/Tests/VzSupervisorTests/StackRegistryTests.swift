import Foundation
import Testing
import VzDaemonKit
@testable import VzSupervisor

/// Stacks that the CLI, MCP or REST steer must reach every client.
@Suite(.serialized)
struct StackRegistryTests {
    private let root = URL(fileURLWithPath: "/tmp/vzreg-\(UUID().uuidString.prefix(8))", isDirectory: true)

    private func directory(_ name: String) throws -> String {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func withServer(_ body: (SupervisorServer, StringBox) throws -> Void) throws {
        let server = try SupervisorServer(stateDirectory: URL(fileURLWithPath: directory("state")))
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }
        let events = StringBox()
        server.events.add(filter: try EventFilter(nil)) { event, _ in
            events.append(event.type)
            return true
        }
        try body(server, events)
    }

    private func register(_ path: String, name: String, on server: SupervisorServer) {
        _ = server.dispatchRPC(method: "stack.register", params: .object(["path": .string(path), "name": .string(name)]))
    }

    @Test func registersOnceAndAnnouncesTheStack() throws {
        try withServer { server, events in
            let path = try directory("shop")
            register(path, name: "shop", on: server)
            // The same directory under another spelling, as /tmp links to /private/tmp.
            register("/private" + path, name: "renamed", on: server)
            let stacks = try server.database.listStacks()
            #expect(stacks.map(\.id) == ["shop"])
            #expect(stacks.map(\.name) == ["shop"])
            waitUntil { !events.snapshot().isEmpty }
            #expect(events.snapshot() == ["stack.registry.changed"])
        }
    }

    @Test func sameDirectoryNameDoesNotReplaceAnotherStack() throws {
        try withServer { server, _ in
            let paths = [try directory("a/infra"), try directory("b/infra")]
            for path in paths { register(path, name: "infra", on: server) }
            let request = RestHTTPRequest(method: "POST", path: "/v1/stacks", query: [:], headers: [:],
                                          body: try JSONEncoder().encode(["path": try directory("c/infra")]))
            #expect(server.restRouter.handle(request).status == 201)
            let stacks = try server.database.listStacks()
            #expect(stacks.count == 3)
            #expect(Set(stacks.map(\.id)).count == 3)
        }
    }

    @Test func repeatedHelperStateIsNoEvent() throws {
        try withServer { server, events in
            func report(_ state: String) {
                _ = server.dispatchRPC(method: "helper.hello", params: .object([
                    "vm_id": .string("shop/web"), "state": .string(state),
                    "pid": .number(42), "bundle": .string("/tmp/bundle"),
                ]))
            }
            for state in ["starting", "running", "running", "running", "failed"] { report(state) }
            waitUntil { events.snapshot().count >= 3 }
            #expect(events.snapshot() == ["vm.state", "vm.state", "vm.state"])
        }
    }

    @Test func eventsDropOnlyTheStatusOfTheirProject() throws {
        let cache = RestStatusCache()
        var reads: [String] = []
        func read(_ project: String) throws {
            _ = try cache.get(path: "/" + project, config: nil) {
                reads.append(project)
                return .object(["sections": .object(["stack": .object(["data": .object(["project": .string(project)])])])])
            }
        }
        func readsAfter(_ event: String, _ data: [String: JSONValue]) throws -> [String] {
            cache.invalidate(after: event, data: data)
            reads = []
            try read("shop")
            try read("lab")
            return reads
        }
        _ = try readsAfter("apply.failed", [:])
        #expect(try readsAfter("vm.state", ["vm_id": .string("shop/web")]) == ["shop"])
        #expect(try readsAfter("apply.finished", ["stack_id": .string("lab:main")]) == ["lab"])
        #expect(try readsAfter("apply.step", ["step": .string("ensure_vms")]).isEmpty)
        #expect(try readsAfter("storage.status.changed", [:]) == ["shop", "lab"])
    }

    private func waitUntil(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline { usleep(5_000) }
    }
}
