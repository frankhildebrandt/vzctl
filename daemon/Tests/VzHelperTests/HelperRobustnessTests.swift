import Darwin
import Foundation
import Testing
import VzDaemonKit
@testable import VzHelper

@Test func helperUsesDedicatedLogDirectoryWhenConfigured() throws {
    let lab = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let logs = lab.appendingPathComponent("private-logs", isDirectory: true)
    #expect(try StatePaths.logsDirectory(environment: ["VZCTL_LOGS_DIR": logs.path]) == logs.standardizedFileURL)
    let library = try FileManager.default.url(for: .libraryDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: false)
    #expect(try StatePaths.logsDirectory(environment: [:]) == library.appendingPathComponent("Logs/vzctl", isDirectory: true))
}

// MARK: - Graceful stop timeout (F76)

struct HelperStopTimeoutTests {
    @Test func defaultGraceIsWellAboveFiveSeconds() {
        #expect(VirtualMachineRuntime.gracefulStopTimeout(environment: [:]) == 25)
        #expect(VirtualMachineRuntime.defaultGracefulStopTimeout > 5)
    }

    @Test func environmentOverrideIsValidated() {
        #expect(VirtualMachineRuntime.gracefulStopTimeout(environment: ["VZCTL_HELPER_STOP_TIMEOUT": "90"]) == 90)
        #expect(VirtualMachineRuntime.gracefulStopTimeout(environment: ["VZCTL_HELPER_STOP_TIMEOUT": " 2.5 "]) == 2.5)
        for bad in ["0", "-1", "abc", "", "1e9", "nan", "inf"] {
            #expect(
                VirtualMachineRuntime.gracefulStopTimeout(environment: ["VZCTL_HELPER_STOP_TIMEOUT": bad]) == 25,
                "\(bad)"
            )
        }
    }
}

// MARK: - Control server waits (F73/F76)

struct AsyncResultBoxTests {
    @Test func finishWinsOnceAndWaitReturnsIt() {
        let box = AsyncResultBox()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            box.finish(.success(.string("first")))
            box.finish(.success(.string("second")))
        }
        let result = box.wait(timeout: 2)
        if case let .success(value)? = result { #expect(value == .string("first")) } else {
            Issue.record("expected success, got \(String(describing: result))")
        }
    }

    @Test func waitTimesOutAndHonoursAbandonment() {
        let started = Date()
        #expect(AsyncResultBox().wait(timeout: 0.2, pollInterval: 0.05) == nil)
        #expect(Date().timeIntervalSince(started) < 2)
        let abandonedAt = Date()
        #expect(AsyncResultBox().wait(timeout: 30, pollInterval: 0.05, abandoned: { true }) == nil)
        #expect(Date().timeIntervalSince(abandonedAt) < 2)
    }
}

private func connect(_ path: String, timeout: TimeInterval = 5) throws -> Int32 {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    var address = try #require(SocketIO.unixAddress(path: path))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    try #require(connected == 0)
    SocketIO.setNoSigPipe(fd)
    SocketIO.setReceiveTimeout(fd, seconds: timeout)
    return fd
}

private func readLine(_ fd: Int32) -> Data? {
    var data = Data()
    var byte: UInt8 = 0
    while Darwin.read(fd, &byte, 1) == 1 {
        if byte == 0x0A { return data }
        data.append(byte)
    }
    return data.isEmpty ? nil : data
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Blocking socket I/O must not run on the cooperative pool: with
/// `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` it has a single thread, which the
/// server's handler Tasks need.
private func offPool<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(with: Result { try body() })
        }
    }
}

@Suite(.serialized)
struct HelperControlServerTests {
    private func makeServer(
        agent: @escaping @Sendable (String, JSONValue?) async throws -> JSONValue
    ) throws -> (HelperControlServer, URL) {
        let state = URL(fileURLWithPath: "/tmp/vzh-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: state.appendingPathComponent("helpers"), withIntermediateDirectories: true
        )
        let server = HelperControlServer(
            vmID: "p/vm",
            stateDirectory: state,
            routeHandler: { _, _ in .null },
            agentHandler: agent,
            mountHandler: { _, _ in .array([]) },
            displayHandler: { .object(["opened": .bool(true)]) }
        )
        try server.start()
        return (server, state)
    }

    /// The display handler can queue behind synchronous tests on the strict
    /// cooperative pool. Bound the wait without imposing a five-second latency test.
    @Test func displayOpensWithoutContactingTheGuest() async throws {
        let guestCalled = Flag()
        let (server, state) = try makeServer { _, _ in
            guestCalled.set()
            return .null
        }
        defer { server.stop(); try? FileManager.default.removeItem(at: state) }
        let path = server.socketPath
        let response = try await offPool {
            let fd = try connect(path, timeout: 60)
            defer { Darwin.close(fd) }
            let request = JSONRPCRequest(method: "display.open", id: .number(42))
            guard SocketIO.writeAll(try JSONRPCFraming.encode(request), to: fd) else {
                throw HelperError.system("write display.open", errno)
            }
            return readLine(fd)
        }
        let line = try #require(response, "missing display.open response")
        let reply = try JSONRPCFraming.decode(JSONRPCResponse.self, from: line)
        #expect(reply.id == .number(42))
        #expect(reply.result == .object(["opened": .bool(true)]))
        #expect(!guestCalled.isSet)
    }

    @Test func slowAgentCallDoesNotBlockOtherRequests() async throws {
        // The slow agent call only finishes after the fast request has been
        // answered. If the server serialized them, the fast read would time
        // out instead. No wall-clock threshold, so loaded CI runners with a
        // strict cooperative pool cannot make this flaky.
        let gate = Flag()
        let (server, state) = try makeServer { method, _ in
            if method == "agent.exec" {
                let deadline = Date().addingTimeInterval(30)
                while !gate.isSet, Date() < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
            return .string(method)
        }
        defer { gate.set(); server.stop(); try? FileManager.default.removeItem(at: state) }
        let path = server.socketPath
        try await offPool {
        let slow = try connect(path, timeout: 30)
        defer { Darwin.close(slow) }
        _ = SocketIO.writeAll(try JSONRPCFraming.encode(JSONRPCRequest(method: "agent.exec", id: .number(1))), to: slow)
        Thread.sleep(forTimeInterval: 0.1)
        let fast = try connect(path, timeout: 25)
        defer { Darwin.close(fast) }
        _ = SocketIO.writeAll(try JSONRPCFraming.encode(JSONRPCRequest(method: "mount.list", id: .number(2))), to: fast)
        let line = try #require(readLine(fast))
        #expect(!gate.isSet)
        #expect(try JSONRPCFraming.decode(JSONRPCResponse.self, from: line).result == .array([]))
        gate.set()
        let slowLine = try #require(readLine(slow))
        #expect(try JSONRPCFraming.decode(JSONRPCResponse.self, from: slowLine).result == .string("agent.exec"))
        }
    }

    @Test func clientHangupCancelsTheRunningTask() async throws {
        let cancelled = Flag()
        let (server, state) = try makeServer { _, _ in
            do {
                try await Task.sleep(for: .seconds(20))
            } catch {
                cancelled.set()
                throw error
            }
            return .null
        }
        defer { server.stop(); try? FileManager.default.removeItem(at: state) }
        let path = server.socketPath
        try await offPool {
            let fd = try connect(path)
            _ = SocketIO.writeAll(try JSONRPCFraming.encode(JSONRPCRequest(method: "agent.exec", id: .number(1))), to: fd)
            Thread.sleep(forTimeInterval: 0.2)
            Darwin.close(fd)
        }
        let deadline = Date().addingTimeInterval(5)
        while !cancelled.isSet, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(cancelled.isSet)
    }

    @Test func unknownMethodsAreRejected() async throws {
        let (server, state) = try makeServer { _, _ in .null }
        defer { server.stop(); try? FileManager.default.removeItem(at: state) }
        let path = server.socketPath
        try await offPool {
            let fd = try connect(path)
            defer { Darwin.close(fd) }
            _ = SocketIO.writeAll(try JSONRPCFraming.encode(JSONRPCRequest(method: "agent.rm-rf", id: .number(1))), to: fd)
            let line = try #require(readLine(fd))
            #expect(try JSONRPCFraming.decode(JSONRPCResponse.self, from: line).error?.code == -32601)
        }
    }
}
