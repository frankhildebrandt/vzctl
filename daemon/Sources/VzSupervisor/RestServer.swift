import Darwin
import Foundation
import VzDaemonKit

final class RestServer: @unchecked Sendable {
    struct Limits: Sendable {
        var maxConnections = 128
        /// `SO_RCVTIMEO` while reading a request (slowloris protection).
        var readTimeout: TimeInterval = 30
        var sendTimeout: TimeInterval = 30
        var maxHeaderBytes = RestHTTP.maxHeaderBytes
        var maxBodyBytes = RestHTTP.maxBodyBytes
    }

    private let listenSpec: RestListenSpec
    private let router: RestRouter
    private let limits: Limits
    private let lock = NSLock()
    private var listenerFD: Int32 = -1
    private var ownsUnixSocket = false
    private var unixPath: String?
    private var activeClients: Set<Int32> = []
    /// TCP mode only: bearer token + Host/Origin checks (UDS keeps peer-UID auth).
    let tcpAuth: RestTCPAuth?

    init(
        listenSpec: RestListenSpec,
        router: RestRouter,
        stateDirectory: URL? = nil,
        limits: Limits = Limits()
    ) throws {
        self.listenSpec = listenSpec
        self.router = router
        self.limits = limits
        if case let .tcp(_, port) = listenSpec {
            let directory = stateDirectory ?? router.stateDirectory
            tcpAuth = try RestTCPAuth.load(
                tokenURL: RestTCPAuth.defaultTokenURL(stateDirectory: directory),
                port: port
            )
        } else {
            tcpAuth = nil
        }
    }

    var description: String { listenSpec.description }

    func start() throws {
        switch listenSpec {
        case let .unix(path):
            try listenUnix(path: path)
        case let .tcp(host, port):
            try listenTCP(host: host, port: port)
        }
        let fd = lock.withLock { listenerFD }
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "rest-accept"
        thread.start()
    }

    func stop() {
        let state = lock.withLock { () -> (Int32, Bool, String?, [Int32]) in
            let fd = listenerFD
            let unlink = ownsUnixSocket
            let path = unixPath
            listenerFD = -1
            ownsUnixSocket = false
            unixPath = nil
            return (fd, unlink, path, Array(activeClients))
        }
        if state.0 >= 0 {
            Darwin.shutdown(state.0, SHUT_RDWR)
            Darwin.close(state.0)
        }
        if state.1, let path = state.2 {
            Darwin.unlink(path)
        }
        // Wake SSE streams / blocked reads; their workers close the descriptors.
        for client in state.3 { Darwin.shutdown(client, SHUT_RDWR) }
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let alive = lock.withLock { listenerFD == fd }
            guard alive else { break }
            let client = Darwin.accept(fd, nil, nil)
            if client < 0 {
                let code = errno
                if code == EINTR || code == ECONNABORTED { continue }
                if code == EMFILE || code == ENFILE {
                    Thread.sleep(forTimeInterval: 0.1)
                    continue
                }
                break
            }
            SocketIO.setNoSigPipe(client)
            let admitted = lock.withLock { () -> Bool in
                guard listenerFD == fd, activeClients.count < limits.maxConnections else { return false }
                activeClients.insert(client)
                return true
            }
            guard admitted else {
                let busy = (try? RestHTTPResponse.error(
                    503, code: .failedPrecondition, message: "too many concurrent connections"
                )) ?? RestHTTPResponse.text(503, "too many concurrent connections")
                SocketIO.setSendTimeout(client, seconds: 1)
                SocketIO.writeAll(RestHTTP.encodeResponse(busy), to: client)
                Darwin.close(client)
                continue
            }
            DispatchQueue.global().async { [self] in
                handleClient(client)
                lock.withLock { _ = activeClients.remove(client) }
                Darwin.close(client)
            }
        }
    }

    private func handleClient(_ client: Int32) {
        if case .unix = listenSpec {
            guard SocketIO.peerUID(client) == geteuid() else { return }
        }
        SocketIO.setReceiveTimeout(client, seconds: limits.readTimeout)
        SocketIO.setSendTimeout(client, seconds: limits.sendTimeout)

        var reader = RestHTTPRequestReader(
            maxHeaderBytes: limits.maxHeaderBytes,
            maxBodyBytes: limits.maxBodyBytes
        )
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(client, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count <= 0 { return }
            buffer.withUnsafeBytes { reader.append(UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
            switch reader.next() {
            case .incomplete:
                continue
            case let .invalid(status, message):
                respondError(client, status: status, code: .badRequest, message: message)
                return
            case let .complete(request):
                if let tcpAuth {
                    if let rejection = tcpAuth.check(request) {
                        respondError(
                            client, status: rejection.status,
                            code: rejection.status == 401 ? .unauthorized : .forbidden,
                            message: rejection.message
                        )
                        return
                    }
                }
                // SSE / long-lived: router may take ownership of the connection.
                if router.handleStreaming(request: request, client: client) {
                    return
                }
                let response = router.handle(request)
                SocketIO.writeAll(RestHTTP.encodeResponse(response), to: client)
                return
            }
        }
    }

    private func respondError(_ client: Int32, status: Int, code: RestErrorCode, message: String) {
        let response = (try? RestHTTPResponse.error(status, code: code, message: message))
            ?? RestHTTPResponse.text(status, message)
        SocketIO.writeAll(RestHTTP.encodeResponse(response), to: client)
    }

    private func listenUnix(path: String) throws {
        if FileManager.default.fileExists(atPath: path) {
            Darwin.unlink(path)
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SupervisorError.system("rest unix socket", errno) }
        var address = try unixAddress(path: path)
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw SupervisorError.system("rest unix bind", errno)
        }
        guard chmod(path, 0o600) == 0 else {
            Darwin.close(fd)
            Darwin.unlink(path)
            throw SupervisorError.system("rest unix chmod", errno)
        }
        guard Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            Darwin.unlink(path)
            throw SupervisorError.system("rest unix listen", errno)
        }
        lock.withLock {
            listenerFD = fd
            ownsUnixSocket = true
            unixPath = path
        }
    }

    private func listenTCP(host: String, port: UInt16) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SupervisorError.system("rest tcp socket", errno) }
        var reuse: Int32 = 1
        setsockopt(
            fd,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuse,
            socklen_t(MemoryLayout<Int32>.size)
        )
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if host == "::1" {
            Darwin.close(fd)
            try listenTCPv6(port: port)
            return
        }
        addr.sin_addr = in_addr(s_addr: inet_addr(host))
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw SupervisorError.system("rest tcp bind", errno)
        }
        guard Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            throw SupervisorError.system("rest tcp listen", errno)
        }
        lock.withLock { listenerFD = fd }
    }

    private func listenTCPv6(port: UInt16) throws {
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SupervisorError.system("rest tcp6 socket", errno) }
        var reuse: Int32 = 1
        setsockopt(
            fd,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuse,
            socklen_t(MemoryLayout<Int32>.size)
        )
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = port.bigEndian
        addr.sin6_addr = in6addr_loopback
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw SupervisorError.system("rest tcp6 bind", errno)
        }
        guard Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            throw SupervisorError.system("rest tcp6 listen", errno)
        }
        lock.withLock { listenerFD = fd }
    }

    private func unixAddress(path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let maxLength = MemoryLayout.size(ofValue: address.sun_path) - 1
        let pathBytes = Array(path.utf8)
        guard pathBytes.count <= maxLength else { throw SupervisorError.socketPathTooLong }
        withUnsafeMutablePointer(to: &address.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLength + 1) { dest in
                for (i, byte) in pathBytes.enumerated() {
                    dest[i] = CChar(bitPattern: byte)
                }
                dest[pathBytes.count] = 0
            }
        }
        return address
    }

}
