import Foundation
import Synchronization
import Testing
@testable import SupervisorKit

private let events = "/v1/events?filter=apply.*,vm.state,docker.default.*,stack.sources.*,stack.registry.*,storage.*"
private let project = SupervisorProject(id: "registry-id", path: "/fixture/lab", name: "Example")
private let statusPath = "/v1/stacks/registry-id/status"
private let jobPath = "/v1/jobs/accepted"
private let noPoll: Duration = .seconds(60)

private struct HostState: Sendable {
    var vm = "stopped"
    var phase = "down"
    var percent = 10

    func reply(_ request: WireRequest, _: Int) -> WireReply {
        switch (request.method, request.path) {
        case ("GET", events): .events(idle: true)
        case ("GET", "/v1/stacks"): .http(200, #"{"stacks":[{"id":"registry-id","name":"Example","path":"/fixture/lab"}]}"#)
        case ("GET", "/v1/vms"): .http(200, #"{"vms":[{"id":"lab/grün","state":"\#(vm)"}]}"#)
        case ("GET", statusPath):
            .http(200, #"{"sections":{"stack":{"data":{"phase":"\#(phase)","project":"lab","stack_id":"lab:main","items":[]}}}}"#)
        case ("POST", "/v1/stacks/registry-id/apply"): .http(202, #"{"jobId":"accepted"}"#)
        case ("GET", jobPath):
            .http(200, #"{"jobId":"accepted","kind":"stack.apply","status":"\#(percent == 100 ? "succeeded" : "running")","progress":{"percent":\#(percent)},"log":[]}"#)
        default: .http(404, "{}")
        }
    }
}

private func frame(_ type: String, _ payload: String) -> Data {
    Data("data: {\"v\":1,\"ts\":\"2026-07-30T08:30:00Z\",\"type\":\"\(type)\",\"data\":\(payload)}\r\n\r\n".utf8)
}

@MainActor private func waitFor(_ description: String, _ check: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(6))
    while !check() {
        try #require(ContinuousClock.now < deadline, "Timed out: \(description)")
        try await Task.sleep(for: .milliseconds(5))
    }
}

private extension WireFixture {
    func count(_ path: String) -> Int { requests.count { $0.path == path } }
    func client() throws -> SupervisorClient { SupervisorClient(endpoint: try .resolve(environment: environment)) }
}

@MainActor @Test func inventoryAndApplyShareEventsAcrossSupervisorRestart() async throws {
    let host = Mutex(HostState())
    let reply: @Sendable (WireRequest, Int) -> WireReply = { request, attempt in
        host.withLock { $0.reply(request, attempt) }
    }
    let first = try WireFixture(reply: reply)
    var server = first
    defer { server.close() }

    // Separate clients as well as separate view lifetimes. Polling is too slow to pass this test.
    let inventory = ProjectWindowModel(api: try first.client(), pollInterval: noPoll, retryInterval: noPoll)
    inventory.start()
    defer { inventory.close() }
    try await waitFor("initial VM snapshot") { inventory.vms.first?.state == "stopped" && first.activeStreams(at: events) == 1 }
    let operations = ProjectOperations(project: project, client: try first.client(), pollInterval: noPoll)
    let view = Task { await operations.watchStatus(interval: noPoll) }
    defer { view.cancel() }
    try await waitFor("late subscriber's own snapshot") { operations.status?.inventory?.phase == "down" }
    operations.submit(.apply, journalID: nil)
    try await waitFor("accepted job") { operations.job?.progress?.percent == 10 }
    #expect(first.count(events) == 1)

    let initialVMReads = first.count("/v1/vms")
    let initialStackReads = first.count(statusPath)
    first.send(Data(": keepalive\r\n\r\n".utf8) + frame("vm.systemd.unit", #"{"vm_id":"lab/grün"}"#)
               + frame("vm.log", "{}"), to: events)
    try await Task.sleep(for: .milliseconds(240))
    #expect(first.count("/v1/vms") == initialVMReads && first.count(statusPath) == initialStackReads)

    host.withLock { $0.vm = "running"; $0.phase = "running"; $0.percent = 45 }
    let vmFrame = frame("vm.state", #"{"vm_id":"lab/grün","state":"running"}"#)
    let split = try #require(vmFrame.firstIndex(of: 0xc3)) + 1
    first.send(vmFrame.prefix(split), to: events)
    try await Task.sleep(for: .milliseconds(20))
    let step = frame("apply.step", #"{"invocation_id":"journal-7","step":"ensure_nets","status":"running"}"#)
    var burst = Data(vmFrame.suffix(from: split))
    for _ in 0..<20 { burst += vmFrame + step }
    first.send(burst, to: events)
    try await waitFor("event-driven VM, project and job snapshots") {
        inventory.vms.first?.state == "running" && operations.status?.inventory?.phase == "running"
            && operations.job?.progress?.percent == 45
    }
    #expect(first.count("/v1/vms") == initialVMReads + 1 && first.count(statusPath) == initialStackReads + 1)

    host.withLock { $0.percent = 65 }
    first.send(step, to: events)
    try await waitFor("apply.step wakes accepted job monitor") { operations.job?.progress?.percent == 65 }
    #expect(first.count("/v1/vms") == initialVMReads + 1)

    first.send(Data("data: {\"v\":1".utf8), to: events)
    first.close()
    // Leave the socket absent through the transport's initial bounded retries.
    try await Task.sleep(for: .milliseconds(650))
    host.withLock { $0.vm = "stopped"; $0.phase = "partial"; $0.percent = 80 }
    server = try WireFixture(restarting: first, reply: reply)
    try await waitFor("recovery snapshots without an event or polling") {
        server.activeStreams(at: events) == 1 && inventory.vms.first?.state == "stopped"
            && operations.status?.inventory?.phase == "partial" && operations.job?.progress?.percent == 80
    }
    #expect(operations.jobID == "accepted")
    inventory.close()
    host.withLock { $0.percent = 100; $0.phase = "down" }
    server.send(frame("apply.finished", #"{"invocation_id":"journal-7","stack_id":"lab:main"}"#), to: events)
    try await waitFor("remaining window's final progress") {
        !operations.busy && operations.job?.status == .succeeded && operations.status?.inventory?.phase == "down"
    }
    #expect(server.count(events) == 1 && server.activeStreams(at: events) == 1)
    view.cancel()
    await view.value
    try await waitFor("last consumer closed the actual socket") { server.activeStreams(at: events) == 0 && server.peerCloses == 1 }
    #expect((first.requests + server.requests).filter { $0.method != "GET" }.map(\.path) == ["/v1/stacks/registry-id/apply"])
}

@MainActor @Test func aStackRegisteredByTheCLIAppearsOnTheDashboard() async throws {
    let rows = Mutex("")
    let server = try WireFixture { request, _ in
        switch request.path {
        case events: .events(idle: true)
        case "/v1/stacks": .http(200, #"{"stacks":[\#(rows.withLock { $0 })]}"#)
        default: .http(404, "{}")
        }
    }
    defer { server.close() }
    let dashboard = ProjectWindowModel(api: try server.client(), pollInterval: noPoll, retryInterval: noPoll)
    dashboard.start(loadVMs: false)
    defer { dashboard.close() }
    let host = HostMonitor(client: try server.client(), operations: ProjectOperationStore(), interval: noPoll)
    let sidebar = Task { await host.watch() }
    defer { sidebar.cancel() }
    try await waitFor("empty registry") {
        dashboard.inventoryState == .ready && host.state == .ready && server.activeStreams(at: events) == 1
    }
    #expect(dashboard.projects.isEmpty && host.projects.isEmpty)

    rows.withLock { $0 = #"{"id":"infra","name":"shop","path":"/fixture/infra"}"# }
    server.send(frame("stack.registry.changed", #"{"stackId":"infra","change":"registered"}"#), to: events)
    try await waitFor("the new stack in window and sidebar") {
        dashboard.projects.map(\.name) == ["shop"] && host.projects.map(\.id) == ["infra"]
    }
}

@MainActor @Test func switchingProjectDuringReconnectDiscardsTheOldInventory() async throws {
    let a = SupervisorProject(id: "first", path: "/fixture/a", name: "same")
    let b = SupervisorProject(id: "second", path: "/fixture/b", name: "same")
    let delayed = DispatchSemaphore(value: 0)
    @Sendable func reply(_ req: WireRequest, delayOld: Bool) -> WireReply {
        switch req.path {
        case events: return .events(idle: true)
        case "/v1/stacks": return .http(200, #"{"stacks":[]}"#)
        case "/v1/vms": return .http(200, #"{"vms":[{"id":"a/vm","state":"running"},{"id":"b/vm","state":"stopped"}]}"#)
        case "/v1/stacks/first/status", "/v1/stacks/second/status":
            let ns = req.path.contains("/first/") ? "a" : "b"
            if delayOld && ns == "a" { _ = delayed.wait(timeout: .now() + 5) }
            return .http(200, #"{"sections":{"stack":{"data":{"project":"\#(ns)","items":[]}}}}"#)
        default: return .http(404, "{}")
        }
    }

    let first = try WireFixture { req, _ in reply(req, delayOld: false) }
    var server = first
    defer { server.close() }
    // A second view keeps its lease throughout the navigation.
    let other = try first.client().subscribeEvents { _ in true }
    defer { other.cancel() }
    let window = ProjectWindowModel(api: try first.client(), pollInterval: noPoll, retryInterval: noPoll)
    window.start(loadVMs: false)
    window.selectProject(a)
    defer { window.close() }
    try await waitFor("first project inventory") { window.vms.map(\.id) == ["a/vm"] && server.activeStreams(at: events) == 1 }
    first.close()
    server = try WireFixture(restarting: first) { req, _ in reply(req, delayOld: true) }
    defer { delayed.signal() }
    try await waitFor("old read in flight after reconnect") { server.count("/v1/stacks/first/status") > 0 }
    window.selectProject(b)
    try await waitFor("new selection wins before old server responds") { window.vms.map(\.id) == ["b/vm"] }
    delayed.signal()
    server.send(frame("vm.state", #"{"vm_id":"a/vm","state":"running"}"#), to: events)
    try await waitFor("new window reload completed") { server.count("/v1/stacks/second/status") >= 2 && window.inventoryState == .ready }
    #expect(window.selectedProject == b && window.vms == [ProjectVM(id: "b/vm", state: "stopped")])
    #expect(server.count(events) == 1 && server.activeStreams(at: events) == 1)
    window.close()
    other.cancel()
    try await waitFor("all interested pages gone") { server.activeStreams(at: events) == 0 }
    #expect((first.requests + server.requests).allSatisfy { $0.method == "GET" })
}

@MainActor @Test func lastConsumerCanBeReplacedDuringTeardownAndOtherEndpointsStayIndependent() async throws {
    let first = try WireFixture { _, _ in .events(idle: true) }
    defer { first.close() }
    let second = try WireFixture { _, _ in .events(idle: true) }
    defer { second.close() }

    let a = try first.client().subscribeEvents { _ in true }
    let b = try second.client().subscribeEvents { _ in true }
    defer { a.cancel(); b.cancel() }
    try await waitFor("one subscription per supervisor") { first.activeStreams(at: events) == 1 && second.activeStreams(at: events) == 1 }
    a.cancel()
    let replacement = try first.client().subscribeEvents { _ in true }
    defer { replacement.cancel() }
    try await waitFor("replacement reader after prior peer closure") {
        first.count(events) == 2 && first.peerCloses == 1 && first.activeStreams(at: events) == 1
    }
    #expect(second.count(events) == 1 && second.peerCloses == 0)
    replacement.cancel()
    b.cancel()
    try await waitFor("both sockets closed") { first.peerCloses == 2 && second.peerCloses == 1 }
}

@MainActor @Test func guestLinesStayInTheirOwnWindowAndDoNotReloadInventory() async throws {
    let vms = ["east/host", "west/host"]
    let paths = vms.map { "/v1/vms/" + SupervisorClient.segment($0) }
    let streams = paths.map { $0 + "/guest-services/main/api/logs/sse?tail=400" }
    let server = try WireFixture { req, _ in
        if req.path == events || streams.contains(req.path) { return .events(idle: true) }
        if req.path == "/v1/stacks" { return .http(200, #"{"stacks":[]}"#) }
        if req.path == "/v1/vms" {
            return .http(200, #"{"vms":[{"id":"east/host","state":"running"},{"id":"west/host","state":"running"}]}"#)
        }
        if let index = paths.firstIndex(of: req.path) {
            return .http(200, #"{"vm":{"id":"\#(vms[index])","state":"running"}}"#)
        }
        if req.path.hasSuffix("/guest-services") { return .http(200, #"{"services":[{"name":"main","kind":"iwatch"}]}"#) }
        return .http(404, "{}")
    }
    defer { server.close() }

    let east = ProjectWindowModel(api: try server.client(), pollInterval: noPoll, retryInterval: noPoll)
    let west = ProjectWindowModel(api: try server.client(), pollInterval: noPoll, retryInterval: noPoll)
    defer { east.close(); west.close() }
    east.start()
    east.selectVM(vms[0])
    west.start()
    west.selectVM(vms[1])
    try await waitFor("window snapshots and three distinct streams") {
        east.logState == .ready && west.logState == .ready && east.inventoryState == .ready && west.inventoryState == .ready
            && ([events] + streams).allSatisfy { server.activeStreams(at: $0) == 1 }
    }
    let reads = server.count("/v1/vms")
    for (index, path) in streams.enumerated() {
        let lines = (1...20).map { "event: line\ndata: {\"index\":\($0),\"text\":\"\(vms[index])\"}\n\n" }.joined()
        server.send(Data(lines.utf8), to: path)
    }
    try await waitFor("distinct log rows in both views") { east.lines.count == 20 && west.lines.count == 20 }
    #expect(Set(east.lines.map(\.text)) == [vms[0]] && Set(west.lines.map(\.text)) == [vms[1]])
    east.close()
    try await waitFor("only east guest stream closed") { server.activeStreams(at: streams[0]) == 0 }
    #expect(server.activeStreams(at: streams[1]) == 1 && server.activeStreams(at: events) == 1)
    #expect(server.count("/v1/vms") == reads && server.count(events) == 1)
    west.close()
    try await waitFor("both remaining streams closed") { server.peerCloses == 3 }
}

@MainActor @Test(arguments: [true, false])
func overlappingStatusReadsPublishTheNewestSurvivingSnapshot(cancelNewer: Bool) async throws {
    let firstRead = DispatchSemaphore(value: 0)
    let secondRead = DispatchSemaphore(value: 0)
    let server = try WireFixture { req, occurrence in
        let gate = occurrence == 1 ? firstRead : secondRead
        _ = gate.wait(timeout: .now() + 5)
        return HostState(phase: occurrence == 1 ? "starting" : "running").reply(req, occurrence)
    }
    defer { server.close(); firstRead.signal(); secondRead.signal() }
    // Two windows showing the same project share its operation model.
    let operations = ProjectOperations(project: project, client: try server.client())
    let first = Task { await operations.refreshStatus() }
    try await waitFor("first view waiting") { server.count(statusPath) == 1 }
    let second = Task { await operations.refreshStatus() }
    try await waitFor("second view waiting") { server.count(statusPath) == 2 }
    if cancelNewer { second.cancel() }
    secondRead.signal()
    await second.value
    firstRead.signal()
    await first.value
    #expect(operations.status?.inventory?.phase == (cancelNewer ? "starting" : "running"))
}
