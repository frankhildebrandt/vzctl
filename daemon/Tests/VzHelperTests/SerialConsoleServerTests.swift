import Darwin
import Foundation
import Testing
import VzDaemonKit
@testable import VzHelper

struct SerialConsoleServerTests {
    @Test func aSecondConsoleCannotDisplaceAnActiveListener() throws {
        let path = "/tmp/vzc-\(UUID().uuidString.prefix(8)).sock"
        let server = try SerialConsoleServer(path: path) { _ in }
        defer { server.stop() }
        #expect(throws: UDSJSONRPCServerError.socketInUse(path)) {
            try SerialConsoleServer(path: path) { _ in }
        }
        let client = try connect(path)
        defer { Darwin.close(client) }
        try waitForFirstByte(of: server, on: client)
    }

    @Test func stalledClientNeitherBlocksOutputNorStop() throws {
        let path = "/tmp/vzc-\(UUID().uuidString.prefix(8)).sock"
        let server = try SerialConsoleServer(path: path) { _ in }
        let client = try connect(path)
        defer { Darwin.close(client) }
        try waitForFirstByte(of: server, on: client)
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            server.broadcast(Data(count: 4 * 1_024 * 1_024))
            server.stop()
            finished.signal()
        }
        #expect(finished.wait(timeout: .now() + 10) == .success)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func clientInputReachesTheGuestAndStopHangsUp() throws {
        let path = "/tmp/vzc-\(UUID().uuidString.prefix(8)).sock"
        let received = DispatchSemaphore(value: 0)
        let server = try SerialConsoleServer(path: path) { data in
            if data == Data("ls\n".utf8) { received.signal() }
        }
        let client = try connect(path)
        defer { Darwin.close(client) }
        #expect(SocketIO.writeAll(Data("ls\n".utf8), to: client))
        #expect(received.wait(timeout: .now() + 5) == .success)
        server.stop()
        var byte: UInt8 = 0
        #expect(Darwin.read(client, &byte, 1) == 0)
    }

    private func connect(_ path: String) throws -> Int32 {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        SocketIO.setReceiveTimeout(descriptor, seconds: 5)
        let connected = SocketIO.withUnixAddress(path: path) { Darwin.connect(descriptor, $0, $1) }
        try #require(connected == 0)
        return descriptor
    }

    /// The server admits clients asynchronously; output proves the admission.
    private func waitForFirstByte(of server: SerialConsoleServer, on client: Int32) throws {
        let deadline = Date().addingTimeInterval(5)
        var descriptor = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
        while Date() < deadline {
            server.broadcast(Data([1]))
            if poll(&descriptor, 1, 20) > 0 { return }
        }
        Issue.record("console client was never admitted")
    }
}
