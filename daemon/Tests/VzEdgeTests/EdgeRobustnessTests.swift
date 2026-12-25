import Darwin
import Foundation
import Testing
import VzDaemonKit
@testable import VzEdge

// MARK: - DNS QR bit / malformed packets (F79)

private func query(_ name: String, flags: UInt16 = 0x0100) -> Data {
    var data = Data([0x12, 0x34, UInt8(flags >> 8), UInt8(flags & 0xFF), 0x00, 0x01, 0, 0, 0, 0, 0, 0])
    for label in name.split(separator: ".") {
        data.append(UInt8(label.utf8.count))
        data.append(contentsOf: label.utf8)
    }
    data.append(0)
    data.append(contentsOf: [0, 1, 0, 1])
    return data
}

private func makeServer() -> DNSServer {
    DNSServer(
        configuration: DNSConfiguration(
            hostAddress: "127.0.0.1", hostPort: 0, guestPort: 0, ttl: 15, upstream: "system"
        ),
        systemResolve: { _, _ in nil }
    )
}

struct DNSPacketRobustnessTests {
    @Test func responsePacketsAreNeverAnswered() {
        let server = makeServer()
        defer { server.shutdown() }
        #expect(DNSServer.isQuery(query("web.dmz.edge.vz.test")))
        let response = query("web.dmz.edge.vz.test", flags: 0x8180)
        #expect(!DNSServer.isQuery(response))
        #expect(server.response(for: response).isEmpty, "QR=1 must not trigger a reply (reflection loop)")
        #expect(!server.response(for: query("web.dmz.edge.vz.test")).isEmpty)
    }

    @Test func runtAndMalformedPacketsNeverCrash() {
        let server = makeServer()
        defer { server.shutdown() }
        #expect(server.response(for: Data()).isEmpty)
        #expect(server.response(for: Data([0x12, 0x34, 0x01])).isEmpty)
        // Header claims a question that is missing / truncated / pointer loop.
        let truncated = Data([0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0, 0x05, 0x61])
        let loop = Data([0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0, 0xC0, 0x0C, 0, 1, 0, 1])
        for packet in [truncated, loop] {
            let reply = server.response(for: packet)
            #expect(reply.count >= 12)
            #expect(reply[2] & 0x80 != 0, "error replies carry QR=1")
            #expect(reply[3] & 0x0F == 1, "FORMERR")
        }
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<2_000 {
            let length = Int.random(in: 0..<80, using: &generator)
            var bytes = (0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) }
            if bytes.count > 2 { bytes[2] &= 0x7F }
            _ = server.response(for: Data(bytes))
        }
    }
}

// MARK: - PortForwardProxy FD lifecycle (F70)

private func listenLoopback() throws -> (Int32, UInt16) {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0, Darwin.listen(fd, 8) == 0 else { throw NSError(domain: "listen", code: Int(errno)) }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    return (fd, UInt16(bigEndian: addr.sin_port))
}

private func freePort() throws -> UInt16 {
    let (fd, port) = try listenLoopback()
    Darwin.close(fd)
    return port
}

private func connectLoopback(_ port: UInt16) throws -> Int32 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let connected = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else { throw NSError(domain: "connect", code: Int(errno)) }
    SocketIO.setNoSigPipe(fd)
    SocketIO.setReceiveTimeout(fd, seconds: 5)
    return fd
}

@Suite(.serialized)
struct PortForwardProxyRobustnessTests {
    @Test func clientCloseClosesBothProxyDescriptors() throws {
        let (backendListener, backendPort) = try listenLoopback()
        defer { Darwin.close(backendListener) }
        let hostPort = try freePort()
        let proxy = PortForwardProxy()
        defer { proxy.shutdown() }
        _ = try proxy.ensure([record(hostPort: hostPort, guestPort: backendPort)])
        for round in 0..<20 {
            let client = try connectLoopback(hostPort)
            let backend = Darwin.accept(backendListener, nil, nil)
            try #require(backend >= 0)
            SocketIO.setReceiveTimeout(backend, seconds: 5)
            #expect(SocketIO.writeAll(Data("ping\(round)".utf8), to: client))
            var buffer = [UInt8](repeating: 0, count: 32)
            #expect(Darwin.read(backend, &buffer, buffer.count) > 0)
            Darwin.close(client)
            // The proxy must close its backend socket → backend sees EOF.
            #expect(Darwin.read(backend, &buffer, buffer.count) == 0, "proxy leaked its backend fd")
            Darwin.close(backend)
        }
        let deadline = Date().addingTimeInterval(3)
        while proxy.sessionCount > 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        #expect(proxy.sessionCount == 0)
    }

    @Test func hostPortCanBeReboundRightAfterItsTargetChanged() throws {
        let (backendListener, backendPort) = try listenLoopback()
        defer { Darwin.close(backendListener) }
        let hostPort = try freePort()
        let proxy = PortForwardProxy()
        defer { proxy.shutdown() }
        for round in 0..<200 {
            _ = try proxy.ensure([record(hostPort: hostPort, guestPort: round.isMultiple(of: 2) ? backendPort : 9)])
        }
    }

    @Test func clientHalfCloseStillReceivesTheResponse() throws {
        let (backendListener, backendPort) = try listenLoopback()
        defer { Darwin.close(backendListener) }
        let hostPort = try freePort()
        let proxy = PortForwardProxy()
        defer { proxy.shutdown() }
        _ = try proxy.ensure([record(hostPort: hostPort, guestPort: backendPort)])
        let client = try connectLoopback(hostPort)
        defer { Darwin.close(client) }
        let backend = Darwin.accept(backendListener, nil, nil)
        try #require(backend >= 0)
        SocketIO.setReceiveTimeout(backend, seconds: 5)
        #expect(SocketIO.writeAll(Data("request".utf8), to: client))
        Darwin.shutdown(client, SHUT_WR)
        #expect(readToEnd(backend) == Data("request".utf8))
        #expect(SocketIO.writeAll(Data("response".utf8), to: backend))
        Darwin.close(backend)
        #expect(readToEnd(client) == Data("response".utf8))
    }

    @Test func sessionCloseReleasesBothDescriptors() throws {
        var pair: [Int32] = [0, 0]
        var pair2: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair2) == 0)
        defer { Darwin.close(pair[1]); Darwin.close(pair2[1]) }
        let released = DispatchSemaphore(value: 0)
        let session = TCPProxySession(client: pair[0], backend: pair2[0]) { _ in released.signal() }
        session.start()
        session.close()
        #expect(released.wait(timeout: .now() + 2) == .success)
        for peer in [pair[1], pair2[1]] {
            SocketIO.setReceiveTimeout(peer, seconds: 2)
            var byte: UInt8 = 0
            #expect(Darwin.read(peer, &byte, 1) == 0)
        }
    }

    /// Optimised builds once relayed one correct byte followed by stack memory.
    @Test func sessionRelaysThePayloadUnchanged() throws {
        var client: [Int32] = [0, 0]
        var backend: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &client) == 0)
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &backend) == 0)
        defer { Darwin.close(client[1]); Darwin.close(backend[1]) }
        let session = TCPProxySession(client: client[0], backend: backend[0]) { _ in }
        session.start()
        defer { session.close() }

        let payload = (0 ..< 1_000).map { UInt8($0 % 251) }
        for (sender, receiver) in [(client[1], backend[1]), (backend[1], client[1])] {
            #expect(Darwin.write(sender, payload, payload.count) == payload.count)
            SocketIO.setReceiveTimeout(receiver, seconds: 2)
            var received = [UInt8](repeating: 0, count: payload.count)
            #expect(Darwin.recv(receiver, &received, received.count, MSG_WAITALL) == payload.count)
            #expect(received == payload)
        }
    }

    @Test func unreachableBackendConnectIsBounded() throws {
        let started = Date()
        #expect(throws: PortProxyError.self) {
            // TEST-NET-1, never routed
            _ = try TCPSocket.connect(address: "192.0.2.1", port: 9, timeout: 0.3)
        }
        #expect(Date().timeIntervalSince(started) < 3)
    }

    private func record(hostPort: UInt16, guestPort: UInt16) -> PortForwardRecord {
        PortForwardRecord(
            bind: "127.0.0.1", hostPort: hostPort, guestIP: "127.0.0.1", guestPort: guestPort,
            vmID: "p/vm", source: "test", project: "p", stack: "s", state: "active", updatedAt: "x"
        )
    }

    private func readToEnd(_ descriptor: Int32) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64)
        while case let count = Darwin.read(descriptor, &buffer, buffer.count), count > 0 {
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }
}
