import Darwin
import Foundation
import Testing
import VzDaemonKit
@testable import VzEdge

@Test func loopbackReachableDetectsOpenListener() throws {
    let (fd, port) = try bindEphemeralListener()
    defer { Darwin.close(fd) }
    #expect(
        HostGatewayIngressProxy.loopbackReachable(
            gateways: ["127.0.0.1"],
            httpPort: port,
            httpsPort: port
        )
    )
}

@Test func loopbackReachableFailsWhenNothingListens() {
    #expect(
        !HostGatewayIngressProxy.loopbackReachable(
            gateways: ["127.0.0.1"],
            httpPort: 1,
            httpsPort: 2
        )
    )
}

@Test func embeddedProcessReaperCountsNoOrphansInEmptyWorkDir() {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("vzctl-reaper-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let count = EmbeddedProcessReaper.countOrphans(
        binary: "/usr/bin/caddy",
        workDir: root.path,
        exceptPID: nil
    )
    #expect(count == 0)
}

@Test func gatewayPreservesUnchangedStreamAndReconnectsAfterHelperDisconnect() throws {
    let (backendListener, backendPort) = try bindEphemeralListener()
    defer { Darwin.close(backendListener) }
    setTestSocketTimeout(backendListener)
    let helper = RestartableAcceptHelper()
    let proxy = HostGatewayIngressProxy(acceptStreamFactory: { _ in try helper.open() })
    defer {
        proxy.shutdown()
        helper.disconnect()
    }
    let binding = HostGatewayIngressProxy.Binding(
        gatewayIP: "127.0.0.1", port: 80,
        backendHost: "127.0.0.1", backendPort: backendPort
    )
    // The test factory uses a socketpair: no privileged port or live helper is touched.
    #expect(proxy.ensure([binding]).skipped.isEmpty)
    try assertForwarding(helper: helper, backendListener: backendListener)
    #expect(proxy.ensure([binding]).skipped.isEmpty)
    #expect(helper.connectionCount == 1)

    helper.disconnect()
    let deadline = Date().addingTimeInterval(3)
    while helper.connectionCount < 2 && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }
    #expect(helper.connectionCount == 2)
    try assertForwarding(helper: helper, backendListener: backendListener)
    #expect(proxy.list() == [binding])
}

@Test func gatewayReopenFinishingAfterShutdownReleasesThePort() throws {
    let helper = RestartableAcceptHelper()
    let reopening = DispatchSemaphore(value: 0)
    let shutDown = DispatchSemaphore(value: 0)
    let proxy = HostGatewayIngressProxy(acceptStreamFactory: { _ in
        if helper.connectionCount == 1 {
            reopening.signal()
            _ = shutDown.wait(timeout: .now() + 5)
        }
        return try helper.open()
    })
    let binding = HostGatewayIngressProxy.Binding(
        gatewayIP: "127.0.0.1", port: 80, backendHost: "127.0.0.1", backendPort: 9
    )
    #expect(proxy.ensure([binding]).skipped.isEmpty)
    helper.disconnect()
    try #require(reopening.wait(timeout: .now() + 5) == .success)
    proxy.shutdown()
    shutDown.signal()
    #expect(helper.waitUntilPeerClosed())
}

@Test func manyIdleIngressConnectionsDoNotStallNewOnes() throws {
    let (backendListener, backendPort) = try bindEphemeralListener()
    defer { Darwin.close(backendListener) }
    setTestSocketTimeout(backendListener)
    let helper = RestartableAcceptHelper()
    let proxy = HostGatewayIngressProxy(acceptStreamFactory: { _ in try helper.open() })
    defer {
        proxy.shutdown()
        helper.disconnect()
    }
    _ = proxy.ensure([.init(gatewayIP: "127.0.0.1", port: 80, backendHost: "127.0.0.1", backendPort: backendPort)])
    var idle: [Int32] = []
    defer { idle.forEach { Darwin.close($0) } }
    for _ in 0..<100 {
        idle.append(try helper.client())
        let backend = Darwin.accept(backendListener, nil, nil)
        try #require(backend >= 0)
        idle.append(backend)
    }
    try assertForwarding(helper: helper, backendListener: backendListener)
}

private final class RestartableAcceptHelper: @unchecked Sendable {
    private let lock = NSLock()
    private var socket: Int32 = -1
    private var count = 0
    /// Kept open: once the sender closed its copy, the kernel's collection of
    /// in-flight descriptors can end a socket the proxy is just receiving.
    private var passed: [Int32] = []
    deinit { passed.forEach { Darwin.close($0) } }
    var connectionCount: Int { lock.withLock { count } }

    func open() throws -> DnsBindClient.TCPAcceptStream {
        let pair = try testSocketPair()
        SocketIO.setReceiveTimeout(pair.0, seconds: 0)
        return lock.withLock {
            socket = pair.1
            count += 1
            return DnsBindClient.TCPAcceptStream(socket: pair.0)
        }
    }

    func disconnect() {
        lock.withLock {
            guard socket >= 0 else { return }
            Darwin.shutdown(socket, SHUT_RDWR)
            Darwin.close(socket)
            socket = -1
        }
    }

    /// True when the proxy hung up the most recent stream.
    func waitUntilPeerClosed() -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if connectionCount == 2, lock.withLock({ SocketIO.peerClosed(socket) }) { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    func client() throws -> Int32 {
        let pair = try testSocketPair()
        do {
            try lock.withLock {
                passed.append(pair.1)
                let response = try JSONEncoder().encode(DnsBind.BindResponse(ok: true, event: "accept"))
                try UnixFDPassing.send(payload: response, fileDescriptor: pair.1, on: socket)
            }
            return pair.0
        } catch {
            Darwin.close(pair.0)
            throw error
        }
    }
}

private func assertForwarding(helper: RestartableAcceptHelper, backendListener: Int32) throws {
    let client = try helper.client()
    defer {
        Darwin.shutdown(client, SHUT_RDWR)
        Darwin.close(client)
    }
    let backend = Darwin.accept(backendListener, nil, nil)
    try #require(backend >= 0)
    defer {
        Darwin.shutdown(backend, SHUT_RDWR)
        Darwin.close(backend)
    }
    setTestSocketTimeout(backend)
    let payload: [UInt8] = [112, 105, 110, 103]
    #expect(payload.withUnsafeBytes { Darwin.write(client, $0.baseAddress, $0.count) } == payload.count)
    var received = [UInt8](repeating: 0, count: payload.count)
    #expect(Darwin.read(backend, &received, received.count) == payload.count)
    #expect(received == payload)
}

private func testSocketPair() throws -> (Int32, Int32) {
    var descriptors: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
        throw POSIXError(.init(rawValue: errno)!)
    }
    for descriptor in descriptors { setTestSocketTimeout(descriptor) }
    return (descriptors[0], descriptors[1])
}

private func setTestSocketTimeout(_ descriptor: Int32) {
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var yes: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
}

private func bindEphemeralListener() throws -> (Int32, UInt16) {
    let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard sock >= 0 else { throw POSIXError(.init(rawValue: errno)!) }
    var yes: Int32 = 1
    setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let bindResult = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindResult == 0 else {
        Darwin.close(sock)
        throw POSIXError(.init(rawValue: errno)!)
    }
    guard Darwin.listen(sock, 8) == 0 else {
        Darwin.close(sock)
        throw POSIXError(.init(rawValue: errno)!)
    }
    var bound = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    guard withUnsafeMutablePointer(to: &bound, {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(sock, $0, &length) == 0
        }
    }) else {
        Darwin.close(sock)
        throw POSIXError(.init(rawValue: errno)!)
    }
    return (sock, UInt16(bigEndian: bound.sin_port))
}
