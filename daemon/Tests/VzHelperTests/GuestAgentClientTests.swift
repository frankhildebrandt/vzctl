import Darwin
import Foundation
import Testing
@testable import VzHelper

@Test func framingAndHelloUseProtocolV1() throws {
    try withMockServer { server in
        let request = try readObject(from: server)
        guard
            request["method"] as? String == "hello",
            let id = request["id"] as? String
        else { return }
        try writeObject(
            [
                "v": 1,
                "id": id,
                "ok": true,
                "result": [
                    "v": 1,
                    "agent_version": "test",
                    "capabilities": [
                        "ping", "version", "exec", "report_ip", "health", "time_hint",
                    ],
                ],
            ],
            to: server
        )
    } client: { client in
        let hello = try client.hello(token: String(repeating: "a", count: 43), helperVersion: "test")
        #expect(hello.version == "test")
        #expect(hello.capabilities.contains("exec"))
    }
}

@Test func timeHintSendsHostTimeAndDecodesCorrection() throws {
    let observedReason = LockedValue<String?>(nil)
    try withMockServer { server in
        let request = try readObject(from: server)
        guard
            let id = request["id"] as? String,
            let params = request["params"] as? [String: Any]
        else { return }
        observedReason.set(params["reason"] as? String)
        try writeObject(
            [
                "v": 1,
                "id": id,
                "ok": true,
                "result": [
                    "observed_guest_unix_ms": 1_785_387_590_000,
                    "offset_ms": 10_000,
                    "action": "stepped",
                ],
            ],
            to: server
        )
    } client: { client in
        let result = try client.timeHint(
            hostUnixMS: 1_785_387_600_000,
            reason: .wake
        )
        #expect(observedReason.get() == "wake")
        #expect(result.observedGuestUnixMS == 1_785_387_590_000)
        #expect(result.offsetMS == 10_000)
        #expect(result.action == .stepped)
    }
}

@Test func helperDeadlineSendsCancelAndCloses() throws {
    let observed = LockedValue<String?>(nil)
    try withMockServer { server in
        let request = try readObject(from: server)
        guard request["method"] as? String == "ping" else { return }
        let cancel = try readObject(from: server)
        observed.set(cancel["method"] as? String)
    } client: { client in
        #expect(throws: GuestAgentError.self) {
            try client.ping(timeout: 0.05)
        }
    }
    #expect(observed.get() == "cancel")
}

@Test func statsDecodesCpuMemoryAndDisk() throws {
    try withMockServer { server in
        let request = try readObject(from: server)
        guard
            request["method"] as? String == "stats",
            let id = request["id"] as? String
        else { return }
        try writeObject(
            [
                "v": 1,
                "id": id,
                "ok": true,
                "result": [
                    "cpu": ["percent": 12.5],
                    "memory": [
                        "used_mib": 512,
                        "total_mib": 1024,
                        "percent": 50.0,
                    ],
                    "disk": [
                        "read_iops": 3.2,
                        "write_iops": 1.1,
                    ],
                ],
            ],
            to: server
        )
    } client: { client in
        let stats = try client.stats()
        let cpu = stats["cpu"] as? [String: Any]
        let memory = stats["memory"] as? [String: Any]
        let disk = stats["disk"] as? [String: Any]
        #expect((cpu?["percent"] as? NSNumber)?.doubleValue == 12.5)
        #expect((memory?["used_mib"] as? NSNumber)?.intValue == 512)
        #expect((memory?["total_mib"] as? NSNumber)?.intValue == 1024)
        #expect((memory?["percent"] as? NSNumber)?.doubleValue == 50)
        #expect((disk?["read_iops"] as? NSNumber)?.doubleValue == 3.2)
        #expect((disk?["write_iops"] as? NSNumber)?.doubleValue == 1.1)
    }
}

@Test func execFailureKeepsStructuredExitAndStreams() throws {
    // Wire contract: exec_failed becomes AgentExecResult for callers that expect
    // exit/stdout/stderr rather than a thrown remote error.
    try withMockServer { server in
        let request = try readObject(from: server)
        guard let id = request["id"] as? String else { return }
        try writeObject(
            [
                "v": 1,
                "id": id,
                "ok": false,
                "error": [
                    "code": "exec_failed",
                    "message": "exit status 7",
                    "details": [
                        "exit": 7,
                        "stdout": "out",
                        "stderr": "err",
                        "truncated": false,
                    ],
                ],
            ],
            to: server
        )
    } client: { client in
        let result = try client.exec(argv: ["/bin/false"])
        #expect(result.exit == 7)
        #expect(result.stdout == "out")
        #expect(result.stderr == "err")
        #expect(result.truncated == false)
    }
}

@Test func reportIPRejectsDotZeroFromGuest() throws {
    try withMockServer { server in
        let request = try readObject(from: server)
        guard let id = request["id"] as? String else { return }
        try writeObject(
            [
                "v": 1,
                "id": id,
                "ok": true,
                "result": [
                    "interfaces": [[
                        "name": "enp0s1",
                        "mac": "02:00:00:00:00:10",
                        "addresses": ["10.90.1.0/24"],
                    ]],
                ],
            ],
            to: server
        )
    } client: { client in
        #expect(throws: GuestAgentError.self) {
            _ = try client.reportIP()
        }
    }
}

@Test func caInjectUsesGuestAgentWireMethod() throws {
    let observedMethod = LockedValue<String?>(nil)
    let observedName = LockedValue<String?>(nil)
    try withMockServer { server in
        let request = try readObject(from: server)
        guard
            let id = request["id"] as? String,
            let params = request["params"] as? [String: Any]
        else { return }
        observedMethod.set(request["method"] as? String)
        observedName.set(params["name"] as? String)
        try writeObject(
            [
                "v": 1,
                "id": id,
                "ok": true,
                "result": [
                    "installed": true,
                    "fingerprint": String(repeating: "a", count: 64),
                    "name": "vzctl-local",
                    "path": "/usr/local/share/ca-certificates/vzctl-local.crt",
                ],
            ],
            to: server
        )
    } client: { client in
        let result = try client.caInject(
            pem: "-----BEGIN CERTIFICATE-----\nCA\n-----END CERTIFICATE-----\n",
            fingerprint: String(repeating: "a", count: 64)
        )
        #expect(result["installed"] as? Bool == true)
    }
    #expect(observedMethod.get() == "ca_inject")
    #expect(observedName.get() == "vzctl-local")
}

@Test func hostTokenRequiresMode0600() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("vzctl-token-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("agent.token")
    let token = Data(repeating: 1, count: 32).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    try token.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    #expect(try AgentToken.load(from: url) == token)
    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
    #expect(throws: HelperError.self) {
        _ = try AgentToken.load(from: url)
    }
}

@Test(arguments: [true, false])
func execBridgeReleasesIdleGuestOnDetachAndDeliversExitAfterStdinEOF(detach: Bool) throws {
    let terminal = try SocketPair()
    let agent = try SocketPair()
    let guest = GuestAgentClient(fileDescriptor: agent.client, ownsFileDescriptor: false)
    let finished = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        HelperExecTTYBridge.forward(clientFD: terminal.server, guest: guest)
        finished.signal()
    }
    // A regression must time out instead of holding a CI worker indefinitely.
    // Busy CI machines have paused the whole suite for 20 seconds.
    var timeout = timeval(tv_sec: 60, tv_usec: 0)
    for fd in [agent.server, terminal.client] {
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
    }
    defer {
        Darwin.shutdown(agent.server, SHUT_RDWR)
        Darwin.shutdown(terminal.client, SHUT_RDWR)
    }
    let eof = try GuestAgentMux.encode(type: .stdinEOF)
    try writeAll(eof, to: terminal.client)
    #expect(try readExactly(eof.count, from: agent.server) == eof)
    if detach {
        Darwin.shutdown(terminal.client, SHUT_RDWR)
        var byte: UInt8 = 0
        #expect(Darwin.read(agent.server, &byte, 1) == 0)
    } else {
        let exit = try GuestAgentMux.encode(type: .exit, payload: Data([27, 0, 0, 0]))
        try writeAll(exit, to: agent.server)
        #expect(try readExactly(exit.count, from: terminal.client) == exit)
    }
    #expect(finished.wait(timeout: .now() + 60) == .success)
}

@Test(arguments: [false, true])
func guestServiceBridgeOnlyForwardsExitWhenMuxWasRequested(mux: Bool) throws {
    let params = try HelperAgentRequest.parseServicesHTTP(.object([
        "name": .string("app"), "path": .string("/api/logs/sse"), "mux": .bool(mux),
    ]))
    let opener = try SocketPair()
    let agent = try SocketPair()
    let guest = GuestAgentClient(fileDescriptor: agent.client, ownsFileDescriptor: false)
    let payload = Data("line".utf8)
    let bytes = try GuestAgentMux.encode(type: .stdout, payload: payload)
        + GuestAgentMux.encode(type: .exit, payload: Data([1, 0, 0, 0]))
    try writeAll(bytes, to: agent.server)
    Darwin.shutdown(agent.server, SHUT_WR)
    HelperGuestServiceBridge.forward(guest: guest, to: opener.server, mux: params.mux)
    let expected = mux ? bytes : payload
    #expect(try readExactly(expected.count, from: opener.client) == expected)
    var extra: UInt8 = 0
    #expect(Darwin.read(opener.client, &extra, 1) == 0)
}

@Test(arguments: [0, 3, 7])
func guestServiceBridgeReleasesQuietGuestWhenTheOpenerLeaves(partialBytes: Int) throws {
    let opener = try SocketPair()
    let agent = try SocketPair()
    let guest = GuestAgentClient(fileDescriptor: agent.client, ownsFileDescriptor: false)
    let finished = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        HelperGuestServiceBridge.forward(guest: guest, to: opener.server)
        finished.signal()
    }
    defer { Darwin.shutdown(agent.server, SHUT_RDWR) }
    let frame = try GuestAgentMux.encode(type: .stdout, payload: Data("line".utf8))
    // Disconnect before a new frame, halfway through its header, or in its body.
    try writeAll(frame + frame.prefix(partialBytes), to: agent.server)
    #expect(try readExactly(4, from: opener.client) == Data("line".utf8))
    Darwin.shutdown(opener.client, SHUT_RDWR)
    #expect(finished.wait(timeout: .now() + 5) == .success)
}

@Test func sessionSocketIsRetiredWhenNobodyConnects() throws {
    let state = URL(fileURLWithPath: "/tmp/vzs-\(UUID().uuidString.prefix(8))", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: state) }
    let socket = try HelperSessionSocket(prefix: "s", vmID: "demo/web", stateDirectory: state)
    #expect(FileManager.default.fileExists(atPath: socket.path))
    #expect(socket.acceptOnce(timeoutMilliseconds: 10) == nil)
    #expect(!FileManager.default.fileExists(atPath: socket.path))
}

@Test func aRetiredSessionLeavesAReplacementAtItsOldPathIntact() throws {
    let state = URL(fileURLWithPath: "/tmp/vzs-\(UUID().uuidString.prefix(8))", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: state) }
    let session = try HelperSessionSocket(prefix: "s", vmID: "demo/web", stateDirectory: state)
    let path = URL(fileURLWithPath: session.path)
    try FileManager.default.removeItem(at: path)
    try Data("keep".utf8).write(to: path)
    #expect(session.acceptOnce(timeoutMilliseconds: 10) == nil)
    #expect(try Data(contentsOf: path) == Data("keep".utf8))
}

/// Runs `handler` on a dedicated thread that is parked in `read` before the client starts.
/// Avoids DispatchQueue.global starvation under parallel Swift Testing on CI.
private func withMockServer(
    _ handler: @escaping @Sendable (Int32) throws -> Void,
    client: (GuestAgentClient) throws -> Void
) throws {
    let pair = try SocketPair()
    let started = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let errorBox = LockedValue<String?>(nil)

    let thread = Thread {
        started.signal()
        do {
            try handler(pair.server)
        } catch {
            errorBox.set(String(describing: error))
        }
        finished.signal()
    }
    thread.qualityOfService = .userInitiated
    thread.start()
    #expect(started.wait(timeout: .now() + 1) == .success)

    // Tiny yield so the thread can enter its blocking read before we write.
    Thread.sleep(forTimeInterval: 0.01)

    let agent = GuestAgentClient(fileDescriptor: pair.client, ownsFileDescriptor: false)
    defer { agent.close() }
    try client(agent)

    #expect(finished.wait(timeout: .now() + 60) == .success)
    if let serverError = errorBox.get() {
        Issue.record("mock server error: \(serverError)")
    }
}

private final class SocketPair: @unchecked Sendable {
    let client: Int32
    let server: Int32

    init() throws {
        var descriptors: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw POSIXError(.ENOTSOCK)
        }
        client = descriptors[0]
        server = descriptors[1]
    }

    deinit {
        Darwin.close(client)
        Darwin.close(server)
    }
}

private final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func set(_ value: Value) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private func readObject(from descriptor: Int32) throws -> [String: Any] {
    let prefix = try readExactly(4, from: descriptor)
    let length = prefix.withUnsafeBytes {
        UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
    }
    let payload = try readExactly(Int(length), from: descriptor)
    guard let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
        throw POSIXError(.EBADMSG)
    }
    return object
}

private func writeObject(_ object: [String: Any], to descriptor: Int32) throws {
    let payload = try JSONSerialization.data(withJSONObject: object)
    var length = UInt32(payload.count).littleEndian
    let prefix = withUnsafeBytes(of: &length) { Data($0) }
    try writeAll(prefix + payload, to: descriptor)
}

private func readExactly(_ count: Int, from descriptor: Int32) throws -> Data {
    var data = Data(count: count)
    var offset = 0
    try data.withUnsafeMutableBytes { buffer in
        while offset < count {
            let received = Darwin.read(
                descriptor,
                buffer.baseAddress!.advanced(by: offset),
                count - offset
            )
            guard received > 0 else { throw POSIXError(.ECONNRESET) }
            offset += received
        }
    }
    return data
}

private func writeAll(_ data: Data, to descriptor: Int32) throws {
    try data.withUnsafeBytes { buffer in
        var offset = 0
        while offset < buffer.count {
            let written = Darwin.write(
                descriptor,
                buffer.baseAddress!.advanced(by: offset),
                buffer.count - offset
            )
            guard written > 0 else { throw POSIXError(.EPIPE) }
            offset += written
        }
    }
}
