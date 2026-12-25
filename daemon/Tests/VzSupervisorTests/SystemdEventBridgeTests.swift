import Dispatch
import Foundation
import Testing
import VzDaemonKit
@testable import VzSupervisor

@Test func systemdBridgeForwardsGuestEventsAndAdvancesTheCursor() throws {
    let state = URL(fileURLWithPath: "/tmp/vzsd-\(UUID().uuidString.prefix(8))", isDirectory: true)
    let helpers = state.appendingPathComponent("helpers", isDirectory: true)
    try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: state) }
    let requests = RequestLog()
    let helper = UDSJSONRPCServer(
        socketPath: helpers.appendingPathComponent("\(StateFileName.socketComponent("demo/web")).sock").path
    ) { line, _ in
        requests.append(line)
        return .respond(JSONRPCResponse(result: .object([
            "events": .array([.object(["unit": .string("nginx.service"), "active": .string("failed")])]),
            "cursor": .string("cursor-1"),
        ]), id: .number(1)))
    }
    try helper.start()
    defer { helper.stop() }

    let emitted = DispatchSemaphore(value: 0)
    let bridge = SystemdEventBridge(
        stateDirectory: state,
        runningVMs: { ["demo/web"] },
        hasSubscriber: { true },
        emit: { type, data in
            #expect(type == "vm.systemd.unit")
            #expect(data["vm_id"] == .string("demo/web"))
            #expect(data["unit"] == .string("nginx.service"))
            emitted.signal()
        }
    )
    bridge.start()
    defer { bridge.stop() }

    #expect(emitted.wait(timeout: .now() + 10) == .success)
    #expect(emitted.wait(timeout: .now() + 10) == .success)
    #expect(requests.sinceCursors.prefix(2) == [nil, "cursor-1"])
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [Data] = []

    func append(_ line: Data) { lock.withLock { lines.append(line) } }

    var sinceCursors: [String?] {
        lock.withLock { lines }.map { line in
            let request = try? JSONRPCFraming.decode(JSONRPCRequest.self, from: line)
            return request?.params?.objectFields?["since"]?.stringValue
        }
    }
}
