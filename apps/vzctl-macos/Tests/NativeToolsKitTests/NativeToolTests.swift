import Foundation
import Network
import SupervisorKit
import Synchronization
import Testing
import WebKit
@testable import NativeToolsKit

@MainActor private func message(_ session: NativeToolSession, _ type: String,
                                _ payload: [String: Any] = [:]) -> [String: Any] {
    session.contextFields.merging(["type": type, "payload": payload]) { _, new in new }
}

@Test @MainActor func messagesStayWithinTheReadyWindowScopeAndTool() {
    let graph = NativeToolSession(tool: .graph, windowID: UUID(), scopeID: "project-a")
    let second = NativeToolSession(tool: .graph, windowID: UUID(), scopeID: "project-a")
    let move = message(graph, "graph.move", ["nodeID": "fixture-vm", "x": 17, "y": 120])
    #expect(!graph.receive(move))
    #expect(graph.receive(message(graph, "ready")))
    #expect(!graph.receive(message(graph, "ready")))
    #expect(graph.receive(move))
    #expect(graph.nodePosition == CGPoint(x: 17, y: 120))
    for (field, invalid): (String, Any) in [
        ("windowID", second.windowID.uuidString), ("sessionID", second.sessionID.uuidString),
        ("scopeID", "project-b"), ("v", true), ("type", "unknown"), ("extra", "ignored?"),
    ] {
        var wrong = move
        wrong[field] = invalid
        #expect(!graph.receive(wrong))
    }
    #expect(second.receive(message(second, "ready")))
    #expect(!second.receive(move))
    #expect(!graph.receive(message(graph, "terminal.resize", ["cols": 80, "rows": 24])))
    for x: Any in [true as Any, Double.infinity as Any, 10_001 as Any] {
        #expect(!graph.receive(message(graph, "graph.move", ["nodeID": "fixture-vm", "x": x, "y": 1])))
    }
    #expect(second.nodePosition == CGPoint(x: 64, y: 64))
}

@Test @MainActor func terminalRejectsInvalidSizesAndByteArraysAndClosesOnce() {
    let session = NativeToolSession(tool: .terminal, windowID: UUID(), scopeID: "project/host")
    #expect(session.receive(message(session, "ready")))
    for bytes: [Any] in [[256], [-1], [1.5], [true], [], Array(repeating: 65, count: 4097)] {
        #expect(!session.receive(message(session, "terminal.input", ["bytes": bytes])))
    }
    #expect(session.lastInput.isEmpty)
    #expect(session.receive(message(session, "terminal.input", ["bytes": [65, 195, 164]])))
    #expect(session.lastInput == "Aä")
    #expect(session.receive(message(session, "terminal.resize", ["cols": 80, "rows": 24])))
    #expect(!session.receive(message(session, "terminal.resize", ["cols": 0, "rows": 24])))
    #expect(!session.receive(message(session, "terminal.resize", ["cols": 81, "rows": true])))
    #expect(session.columns == 80 && session.rows == 24)
    #expect(session.receive(message(session, "terminal.close")))
    #expect(session.closed && !session.ready)
    #expect(!session.receive(message(session, "terminal.input", ["bytes": [66]])))
    #expect(session.lastInput == "Aä")
}

@Test @MainActor func realWebViewLoadsOnlyItsOwnPageAndClearsItsHandler() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let html = """
        <!doctype html><meta charset="utf-8"><script defer src="./graph.js"></script><main>Fixture</main>
        """
    let js = """
        function emit(type,payload) {
            window.webkit.messageHandlers.vzctlEmbed.postMessage({...window.vzctlEmbed,type,payload});
        }
        let locale = window.vzctlLocale;
        window.vzctlReceive = m => {
            if (m.type === 'ui.locale') locale = m.payload.locale;
            if (m.type === 'graph.position') emit('graph.move',m.payload);
        };
        emit('ready',{});
        """
    try Data(html.utf8).write(to: directory.appendingPathComponent("graph.html"))
    try Data(js.utf8).write(to: directory.appendingPathComponent("graph.js"))
    let host = NativeToolHost(directory: directory)
    let session = NativeToolSession(tool: .graph, windowID: UUID(), scopeID: "fixture")
    host.mount(session, language: .deDE)
    defer { host.unmount() }
    let view = try #require(host.subviews.first as? WKWebView)
    try await waitFor { session.ready || session.error != nil }
    try #require(session.ready, "\(session.error?.text(.deDE) ?? "Lokale Seite antwortet nicht")")
    #expect(try await view.evaluateJavaScript("locale") as? String == "deDE")
    host.mount(session, language: .enUS)
    #expect(try await view.evaluateJavaScript("locale") as? String == "enUS")
    #expect(host.subviews.first === view)
    let point = CGPoint(x: 200, y: 148)
    session.moveNode(to: point)
    try await waitFor { session.nodePosition == point }
    _ = try await view.evaluateJavaScript("location.assign('vzctl-embed://bundle/terminal.html');true")
    try await Task.sleep(for: .milliseconds(100))
    #expect(view.url?.absoluteString == "vzctl-embed://bundle/graph.html")
    #expect(!session.closed)

    // The test HTML has no CSP: measure the native policy independently on a
    // real loopback listener without contacting any external host.
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    let listener = try NWListener(using: parameters)
    let connections = Mutex(0)
    listener.newConnectionHandler = { connection in
        connections.withLock { $0 += 1 }
        connection.cancel()
    }
    listener.start(queue: DispatchQueue(label: "embed-offline-test"))
    defer { listener.cancel() }
    try await waitFor { listener.port != nil }
    let port = try #require(listener.port?.rawValue)
    let address = ["url": "http://127.0.0.1:\(port)/fixture"]
    let blocked = try await view.callAsyncJavaScript(
        "try { await fetch(url,{mode:'no-cors'}); return false; } catch { return true; }",
        arguments: address, contentWorld: .page
    )
    #expect(blocked as? Bool == true)
    let noPopup = try await view.callAsyncJavaScript("return window.open(url) === null", arguments: address, contentWorld: .page)
    #expect(noPopup as? Bool == true)
    _ = try await view.callAsyncJavaScript("location.assign(url); return true", arguments: address, contentWorld: .page)
    try await Task.sleep(for: .milliseconds(100))
    #expect(connections.withLock { $0 } == 0)
    #expect(view.url?.absoluteString == "vzctl-embed://bundle/graph.html")
    #expect(session.ready && !session.closed)
    session.close()
    let removed = try await view.evaluateJavaScript("typeof window.webkit?.messageHandlers?.vzctlEmbed === 'undefined'")
    #expect(removed as? Bool == true)
    host.unmount()
    #expect(host.subviews.isEmpty)
}

private struct BridgeTimedOut: Error {}

@MainActor private func waitFor(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw BridgeTimedOut() }
        try await Task.sleep(for: .milliseconds(25))
    }
}

@Test @MainActor func topologyRejectsRequestsOutsideItsLoadedProject() throws {
    let client = SupervisorClient(endpoint: try .resolve(environment: ["VZCTL_STATE_DIR": "/tmp/vz-unmounted"]))
    let project = SupervisorProject(id: "only-here", path: "/fixture", name: "test")
    let session = NativeToolSession(project: project, windowID: UUID(), client: client)
    #expect(session.receive(message(session, "ready")))
    #expect(!session.receive(message(session, "topology.writeConfig", ["id": 1, "text": "never loaded"])))
    #expect(!session.receive(message(session, "topology.load", ["id": 1, "project": "other"])))
    #expect(!session.receive(message(session, "topology.load", ["id": true])))
    #expect(!session.receive(message(session, "topology.request", ["id": 1, "path": "/v1/stacks"])))
    #expect(!session.receive(message(session, "topology.saving", ["value": 1])))
    #expect(session.receive(message(session, "topology.saving", ["value": true])))
    #expect(session.topology?.saving == true)
    var stale = message(session, "topology.saving", ["value": false])
    stale["scopeID"] = "elsewhere"
    #expect(!session.receive(stale))
    #expect(session.topology?.saving == true)
    let other = NativeToolSession(project: project, windowID: UUID(), client: client)
    #expect(other.receive(message(other, "ready")))
    let changed = message(session, "topology.changes", ["value": true])
    #expect(session.receive(changed))
    #expect(session.topology?.hasChanges == true)
    #expect(!other.receive(changed))
    #expect(other.topology?.hasChanges == false)
    #expect(!session.receive(message(session, "topology.changes", ["value": 0])))
    #expect(session.topology?.hasChanges == true)
    session.close()
    #expect(!session.receive(message(session, "topology.load", ["id": 1])))
}

private actor InterruptedTopologySave: TopologyFiles {
    struct Write: Equatable {
        let file: ProjectTopologyFiles.File
        let expected: String?
    }
    private(set) var writes: [Write] = []
    func config() -> String { "# loaded\n" }
    func diagram() -> String? { nil }
    func validate() -> Bool { true }
    func write(_ file: ProjectTopologyFiles.File, text: String, expected: String?) throws {
        writes.append(Write(file: file, expected: expected))
        if writes.count == 2 { throw URLError(.networkConnectionLost) }
    }
}

@Test @MainActor func topologyRetryRetainsTheUnacknowledgedLayoutAndAdvancesTheSavedYAML() async throws {
    let files = InterruptedTopologySave()
    let project = SupervisorProject(id: "fixture", path: "/tmp/example", name: "test")
    let session = NativeToolSession(project: project, windowID: UUID(), files: files)
    defer { session.close() }
    #expect(session.receive(message(session, "ready")))
    func send(_ type: String, _ id: Int, text: String? = nil) async throws {
        var payload: [String: Any] = ["id": id]
        if let text { payload["text"] = text }
        try await waitFor { session.receive(message(session, "topology." + type, payload)) }
    }
    try await send("load", 1)
    try await send("writeConfig", 2, text: "# edited\n")
    try await send("writeDiagram", 3, text: "{}")
    try await send("writeConfig", 4, text: "# edited\n")
    try await send("writeDiagram", 5, text: "{}")
    try await send("writeDiagram", 6, text: "{ }")
    try await send("validate", 7)
    #expect(await files.writes == [
        .init(file: .config, expected: "# loaded\n"), .init(file: .diagram, expected: nil),
        .init(file: .config, expected: "# edited\n"), .init(file: .diagram, expected: nil),
        .init(file: .diagram, expected: "{}"),
    ])
}
