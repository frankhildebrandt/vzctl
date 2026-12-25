import Darwin
import Foundation
import VzDaemonKit

/// IPv4 stream sockets shared by the edge proxies and readiness probes.
enum TCPSocket {
    static func listen(address: String, port: UInt16) throws -> Int32 {
        guard var target = socketAddress(address, port) else { throw PortProxyError.invalidAddress(address) }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { throw PortProxyError.bindFailed(address, port, errno) }
        var reuse: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        let bound = withSocketAddress(&target) { Darwin.bind(descriptor, $0, $1) }
        guard bound == 0, Darwin.listen(descriptor, 32) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw code == EADDRINUSE
                ? PortProxyError.collision(address, port)
                : PortProxyError.bindFailed(address, port, code)
        }
        return descriptor
    }

    /// Bounded connect: an unreachable peer must not hold the caller for the
    /// kernel's SYN timeout of about 75 seconds.
    static func connect(address: String, port: UInt16, timeout: TimeInterval) throws -> Int32 {
        guard var target = socketAddress(address, port) else { throw PortProxyError.invalidAddress(address) }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { throw PortProxyError.connectFailed(address, port, errno) }
        SocketIO.setNoSigPipe(descriptor)
        let code = connect(descriptor, to: &target, timeout: timeout)
        guard code == 0 else {
            Darwin.close(descriptor)
            throw PortProxyError.connectFailed(address, port, code)
        }
        return descriptor
    }

    static func canConnect(address: String, port: UInt16, timeout: TimeInterval = 2) -> Bool {
        guard let descriptor = try? connect(address: address, port: port, timeout: timeout) else { return false }
        Darwin.close(descriptor)
        return true
    }

    /// Returns 0 or an errno value. The socket is back in blocking mode afterwards.
    private static func connect(_ descriptor: Int32, to address: inout sockaddr_in, timeout: TimeInterval) -> Int32 {
        let flags = fcntl(descriptor, F_GETFL)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
        defer { _ = fcntl(descriptor, F_SETFL, flags) }
        if withSocketAddress(&address, { Darwin.connect(descriptor, $0, $1) }) == 0 { return 0 }
        guard errno == EINPROGRESS else { return errno }
        var poller = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return ETIMEDOUT }
            let ready = poll(&poller, 1, Int32(max(1, remaining * 1_000)))
            if ready < 0 {
                if errno == EINTR { continue }
                return errno
            }
            if ready == 0 { return ETIMEDOUT }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else { return errno }
            return error
        }
    }

    private static func socketAddress(_ address: String, _ port: UInt16) -> sockaddr_in? {
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &target.sin_addr) == 1 else { return nil }
        return target
    }

    private static func withSocketAddress(
        _ address: inout sockaddr_in,
        _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) -> Int32 {
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}
