import Darwin
import Foundation
import Testing
@testable import VzDaemonKit

// MARK: - Helpers

private func shortSocketPath(_ tag: String) -> String {
    // sun_path is ~104 bytes; keep test sockets short.
    "/tmp/vzt-\(tag)-\(UUID().uuidString.prefix(8)).sock"
}

private func connectUnix(_ path: String) throws -> Int32 {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0, var address = SocketIO.unixAddress(path: path) else {
        throw NSError(domain: "socket", code: Int(errno))
    }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else {
        Darwin.close(fd)
        throw NSError(domain: "connect", code: Int(errno))
    }
    SocketIO.setNoSigPipe(fd)
    SocketIO.setReceiveTimeout(fd, seconds: 5)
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

private func echoServer(
    _ path: String,
    options: UDSJSONRPCServer.Options = .init()
) throws -> UDSJSONRPCServer {
    let server = UDSJSONRPCServer(socketPath: path, options: options) { line, _ in
        guard let request = try? JSONRPCFraming.decode(JSONRPCRequest.self, from: line) else {
            return .respond(JSONRPCResponse(
                error: JSONRPCError(code: -32700, message: "Parse error"), id: .null
            ))
        }
        return .respond(JSONRPCResponse(result: .string(request.method), id: request.id ?? .null))
    }
    try server.start()
    return server
}

// MARK: - UDSJSONRPCServer (F73)

@Suite(.serialized)
struct UDSJSONRPCServerTests {
    @Test func answersMultipleRequestsPerConnectionWithUserOnlySocket() throws {
        let path = shortSocketPath("rpc")
        let server = try echoServer(path)
        defer { server.stop() }
        var info = stat()
        #expect(stat(path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)

        let fd = try connectUnix(path)
        defer { Darwin.close(fd) }
        for method in ["a", "b"] {
            let request = try JSONRPCFraming.encode(JSONRPCRequest(method: method, id: .number(1)))
            #expect(SocketIO.writeAll(request, to: fd))
            let line = try #require(readLine(fd))
            let response = try JSONRPCFraming.decode(JSONRPCResponse.self, from: line)
            #expect(response.result == .string(method))
        }
    }

    @Test func oversizedRequestLineIsRejectedAndConnectionClosed() throws {
        let path = shortSocketPath("cap")
        let server = try echoServer(path, options: .init(maxLineBytes: 1_024))
        defer { server.stop() }
        let fd = try connectUnix(path)
        defer { Darwin.close(fd) }
        #expect(SocketIO.writeAll(Data(repeating: 0x41, count: 4_096), to: fd))
        let line = try #require(readLine(fd))
        let response = try JSONRPCFraming.decode(JSONRPCResponse.self, from: line)
        #expect(response.error?.code == -32600)
        var byte: UInt8 = 0
        #expect(Darwin.read(fd, &byte, 1) == 0)
    }

    @Test func idleClientIsDroppedAfterReadTimeout() throws {
        let path = shortSocketPath("idle")
        let server = try echoServer(path, options: .init(readTimeout: 0.3))
        defer { server.stop() }
        let fd = try connectUnix(path)
        defer { Darwin.close(fd) }
        // Partial line, then silence: the server must hang up instead of pinning a thread.
        #expect(SocketIO.writeAll(Data("{\"jsonrpc\"".utf8), to: fd))
        var byte: UInt8 = 0
        let started = Date()
        #expect(Darwin.read(fd, &byte, 1) == 0)
        #expect(Date().timeIntervalSince(started) < 4)
    }

    @Test func connectionsBeyondTheCapAreClosed() throws {
        let path = shortSocketPath("max")
        let server = try echoServer(path, options: .init(maxConnections: 1))
        defer { server.stop() }
        let first = try connectUnix(path)
        defer { Darwin.close(first) }
        // Make sure the first connection is admitted before opening the second.
        let ping = try JSONRPCFraming.encode(JSONRPCRequest(method: "ping", id: .number(1)))
        #expect(SocketIO.writeAll(ping, to: first))
        #expect(readLine(first) != nil)
        let second = try connectUnix(path)
        defer { Darwin.close(second) }
        var byte: UInt8 = 0
        #expect(Darwin.read(second, &byte, 1) == 0)
        #expect(server.connectionCount == 1)
    }

    @Test func singleRequestModeClosesAfterOneResponse() throws {
        let path = shortSocketPath("one")
        let server = try echoServer(path, options: .init(singleRequest: true))
        defer { server.stop() }
        let fd = try connectUnix(path)
        defer { Darwin.close(fd) }
        var payload = try JSONRPCFraming.encode(JSONRPCRequest(method: "a", id: .number(1)))
        payload.append(try JSONRPCFraming.encode(JSONRPCRequest(method: "b", id: .number(2))))
        #expect(SocketIO.writeAll(payload, to: fd))
        #expect(readLine(fd) != nil)
        #expect(readLine(fd) == nil)
    }

    @Test func liveSocketIsNotStolenAndStopUnlinks() throws {
        let path = shortSocketPath("live")
        let server = try echoServer(path)
        let rival = UDSJSONRPCServer(socketPath: path) { _, _ in .none }
        #expect(throws: UDSJSONRPCServerError.socketInUse(path)) { try rival.bindAndListen() }
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
        server.stop() // idempotent
    }

    @Test func boundAndBackloggedSocketsSurviveUntilTheOwnerCloses() throws {
        let path = shortSocketPath("owner")
        defer { Darwin.unlink(path) }
        let rival = UDSJSONRPCServer(socketPath: path) { _, _ in .none }
        defer { rival.stop() }
        do {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            try #require(fd >= 0)
            defer { Darwin.close(fd) }
            try #require(SocketIO.withUnixAddress(path: path) { Darwin.bind(fd, $0, $1) } == 0)
            // Both before listen and at capacity, Darwin can refuse a stream connect.
            #expect(throws: UDSJSONRPCServerError.socketInUse(path)) { try rival.bindAndListen() }
            try #require(Darwin.listen(fd, 1) == 0)
            let queued = try connectUnix(path)
            defer { Darwin.close(queued) }
            #expect(throws: UDSJSONRPCServerError.socketInUse(path)) { try rival.bindAndListen() }
        }
        // A crash leaves the filesystem entry with no bound socket.
        let noProbe = UDSJSONRPCServer(socketPath: path, options: .init(probeExistingSocket: false)) { _, _ in .none }
        #expect(throws: UDSJSONRPCServerError.self) { try noProbe.bindAndListen() }
        try rival.bindAndListen()
        Darwin.close(try connectUnix(path))
    }

    @Test func staleSocketWaitsForAnotherReclaimerInTheSameDirectory() throws {
        let directory = shortSocketPath("reclaim")
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/a.sock"
        let stale = try UnixSocketFile.listen(path: path, backlog: 1)
        Darwin.close(stale.fd)
        let lock = Darwin.open(directory, O_RDONLY | O_DIRECTORY)
        try #require(lock >= 0)
        defer { Darwin.close(lock) }
        try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
        let released = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            usleep(50_000)
            _ = flock(lock, LOCK_UN)
            released.signal()
        }
        defer { released.wait() }
        let replacement = try UnixSocketFile.listen(path: path, backlog: 1)
        defer { Darwin.close(replacement.fd) }
        Darwin.close(try connectUnix(path))
    }

    @Test func deniedProbePreservesTheListener() throws {
        guard geteuid() != 0 else { return }
        let path = shortSocketPath("denied")
        let server = try echoServer(path)
        defer { server.stop() }
        try #require(chmod(path, 0) == 0)
        let rival = UDSJSONRPCServer(socketPath: path) { _, _ in .none }
        #expect(throws: UDSJSONRPCServerError.system("probe \(path)", EACCES)) { try rival.bindAndListen() }
        try #require(chmod(path, 0o600) == 0)
        Darwin.close(try connectUnix(path))
    }

    @Test func filesAndSymlinksAreNeverReclaimed() throws {
        let path = shortSocketPath("file")
        let link = shortSocketPath("link")
        defer { Darwin.unlink(path); Darwin.unlink(link) }
        try Data("keep".utf8).write(to: URL(fileURLWithPath: path))
        try #require(symlink(path, link) == 0)
        for candidate in [path, link] {
            let server = UDSJSONRPCServer(socketPath: candidate) { _, _ in .none }
            #expect(throws: UDSJSONRPCServerError.self) { try server.bindAndListen() }
        }
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "keep")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == path)
    }

    @Test func stoppingTheOldServerPreservesAReplacementListener() throws {
        let path = shortSocketPath("new")
        let old = try echoServer(path)
        defer { old.stop() }
        try #require(Darwin.unlink(path) == 0)
        let replacement = try echoServer(path)
        defer { replacement.stop() }
        old.stop()
        Darwin.close(try connectUnix(path))
    }

    @Test func idleConnectionsDoNotExhaustTheHandlers() throws {
        let path = shortSocketPath("idle")
        let server = try echoServer(path)
        defer { server.stop() }
        let ping = try JSONRPCFraming.encode(JSONRPCRequest(method: "a", id: .number(1)))
        var connections: [Int32] = []
        defer { connections.forEach { Darwin.close($0) } }
        for _ in 0..<150 {
            let connection = try connectUnix(path)
            connections.append(connection)
            #expect(SocketIO.writeAll(ping, to: connection))
            _ = try #require(readLine(connection), "connection \(connections.count) got no answer")
        }
    }

    @Test func lineReaderSplitsAcrossChunksAndSkipsEmptyLines() throws {
        var reader = LineReader(maxLineBytes: 16)
        reader.append(Data("ab".utf8))
        #expect(reader.nextLine() == nil)
        reader.append(Data("c\n\n\nde\nf".utf8))
        #expect(try reader.nextLine()?.get() == Data("abc".utf8))
        #expect(try reader.nextLine()?.get() == Data("de".utf8))
        #expect(reader.nextLine() == nil)
        reader.append(Data(repeating: 0x41, count: 32))
        #expect(throws: LineReader.LineTooLong.self) { try reader.nextLine()?.get() }
    }
}

// MARK: - EventFanout (F74)

struct EventFanoutTests {
    @Test func stuckSubscriberIsDroppedWithoutBlockingEmitter() throws {
        let fanout = EventFanout(maxPendingPerSubscriber: 4)
        let release = DispatchGroup()
        release.enter()
        defer { release.leave() }
        let slowEntered = DispatchSemaphore(value: 0)
        let fastDelivered = DispatchSemaphore(value: 0)
        let dropped = DispatchSemaphore(value: 0)
        let fastCount = Counter()
        let filter = try EventFilter(nil)
        _ = fanout.add(filter: filter, onDrop: { dropped.signal() }) { _, _ in
            slowEntered.signal()
            release.wait()
            return true
        }
        _ = fanout.add(filter: filter) { _, _ in
            fastCount.increment()
            fastDelivered.signal()
            return true
        }
        let emitter = DispatchWorkItem {
            for index in 0..<50 {
                let event = EventEnvelope(type: "vm.state", data: ["n": .number(Double(index))])
                fanout.emit(event, encoded: Data())
                // Only the blocked subscriber should build a backlog. Let the
                // healthy writer consume each event before submitting the next.
                if index == 0, slowEntered.wait(timeout: .now() + 5) != .success { return }
                guard fastDelivered.wait(timeout: .now() + 5) == .success else { return }
            }
        }
        DispatchQueue.global().async(execute: emitter)
        try #require(emitter.wait(timeout: .now() + 5) == .success, "emit stalled behind the blocked subscriber")
        #expect(dropped.wait(timeout: .now() + 2) == .success)
        #expect(fanout.count == 1)
        #expect(fastCount.value == 50)
    }

    @Test func failedDeliveryDropsSubscriberAndFilterIsHonoured() throws {
        let fanout = EventFanout()
        let dropped = DispatchSemaphore(value: 0)
        let seen = Counter()
        _ = fanout.add(filter: try EventFilter("apply.*"), onDrop: { dropped.signal() }) { _, _ in
            seen.increment()
            return false
        }
        fanout.emit(EventEnvelope(type: "vm.state", data: [:]), encoded: Data())
        #expect(fanout.hasSubscriber(matching: "apply.step"))
        #expect(!fanout.hasSubscriber(matching: "vm.state"))
        fanout.emit(EventEnvelope(type: "apply.step", data: [:]), encoded: Data())
        #expect(dropped.wait(timeout: .now() + 2) == .success)
        #expect(seen.value == 1)
        #expect(fanout.count == 0)
    }

    @Test func removeWaitsForInFlightDelivery() throws {
        let fanout = EventFanout()
        let entered = DispatchSemaphore(value: 0)
        let finished = Counter()
        let id = fanout.add(filter: try EventFilter(nil)) { _, _ in
            entered.signal()
            Thread.sleep(forTimeInterval: 0.2)
            finished.increment()
            return true
        }
        fanout.emit(EventEnvelope(type: "x", data: [:]), encoded: Data())
        #expect(entered.wait(timeout: .now() + 2) == .success)
        fanout.remove(id)
        #expect(finished.value == 1, "remove() returns only after the writer finished")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

// MARK: - ProcessIdentity (F78) / RLIMIT (F70)

struct ProcessIdentityTests {
    @Test func identityMatchesOnlyTheSameProcessIncarnation() throws {
        let me = try #require(ProcessIdentity.current(pid: getpid()))
        #expect(me.isAlive)
        #expect(me.startMicroseconds > 0)
        let reused = ProcessIdentity(pid: getpid(), startMicroseconds: me.startMicroseconds &+ 1)
        #expect(!reused.isAlive)
        #expect(reused.signal(0) == ESRCH, "a reused pid must never be signalled")
        #expect(ProcessIdentity.current(pid: 0) == nil)
    }

    @Test func exitedChildIsNoLongerAlive() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        let identity = ProcessIdentity.current(pid: process.processIdentifier)
        process.waitUntilExit()
        if let identity {
            #expect(!identity.isAlive)
            #expect(identity.signal(SIGTERM) == ESRCH)
        }
    }

    @Test func fileDescriptorLimitIsRaisedTowardsTarget() {
        var before = rlimit()
        #expect(getrlimit(RLIMIT_NOFILE, &before) == 0)
        let raised = SocketIO.raiseFileDescriptorLimit(target: 4_096)
        #expect(raised >= min(before.rlim_cur, 4_096))
        var after = rlimit()
        #expect(getrlimit(RLIMIT_NOFILE, &after) == 0)
        #expect(after.rlim_cur == raised)
    }

    @Test func unixAddressHelperRejectsPathsThatDoNotFitSunPath() {
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        let fits = "/" + String(repeating: "a", count: capacity - 2)
        let tooLong = fits + "b"
        var lengths: [socklen_t] = []
        #expect(SocketIO.withUnixAddress(path: fits) { address, length -> Bool in
            lengths.append(length)
            return address.pointee.sa_family == sa_family_t(AF_UNIX)
        } == true)
        #expect(lengths == [socklen_t(MemoryLayout<sockaddr_un>.size)])
        #expect(SocketIO.withUnixAddress(path: tooLong) { _, _ in true } == nil)
        #expect(SocketIO.unixAddress(path: tooLong) == nil)
    }
}

// MARK: - vz-dns-bind allowlist (F82)

struct DnsBindAllowlistTests {
    @Test func onlyDNSAndIngressPortsAreBindable() throws {
        for port: UInt16 in [53, 80, 443] {
            try DnsBind.validate(DnsBind.BindRequest(address: "127.0.0.1", port: port))
        }
        for port: UInt16 in [22, 25, 111, 631, 1023] {
            #expect(throws: DnsBind.ValidationError.portNotAllowed(port)) {
                try DnsBind.validate(DnsBind.BindRequest(address: "127.0.0.1", port: port, proto: "tcp"))
            }
        }
    }

    @Test func wildcardMulticastAndBroadcastAreRejected() {
        for address in ["0.0.0.0", "224.0.0.251", "239.1.2.3", "255.255.255.255"] {
            #expect(throws: DnsBind.ValidationError.addressNotAllowed(address)) {
                try DnsBind.validate(DnsBind.BindRequest(address: address, port: 53))
            }
        }
    }

    @Test func runtimeAllowlistAcceptsLoopbackAndManagedBridgesOnly() {
        let interfaces = [
            DnsBind.InterfaceAddress(name: "lo0", address: "127.0.0.1"),
            DnsBind.InterfaceAddress(name: "en0", address: "192.168.1.20"),
            DnsBind.InterfaceAddress(name: "bridge100", address: "10.80.0.254"),
            DnsBind.InterfaceAddress(name: "bridge101", address: "10.81.0.254"),
            DnsBind.InterfaceAddress(name: "bridgeX", address: "10.99.0.254"),
        ]
        #expect(DnsBind.isAllowedBindAddress("127.0.0.1", interfaces: interfaces))
        #expect(DnsBind.isAllowedBindAddress("10.80.0.254", interfaces: interfaces))
        #expect(DnsBind.isAllowedBindAddress("10.80.0.253", interfaces: interfaces))
        #expect(DnsBind.isAllowedBindAddress("10.81.0.254", interfaces: interfaces))
        #expect(!DnsBind.isAllowedBindAddress("10.80.0.2", interfaces: interfaces))
        #expect(!DnsBind.isAllowedBindAddress("192.168.1.20", interfaces: interfaces))
        #expect(!DnsBind.isAllowedBindAddress("10.99.0.254", interfaces: interfaces))
        #expect(!DnsBind.isAllowedBindAddress("not-an-ip", interfaces: interfaces))
        #expect(DnsBind.isManagedBridge("bridge100"))
        #expect(!DnsBind.isManagedBridge("bridge"))
        #expect(!DnsBind.isManagedBridge("en0"))
    }
}
