import Darwin
import Dispatch
import Foundation
import VzDaemonKit

enum PortProxyError: Error, CustomStringConvertible {
    case bindFailed(String, UInt16, Int32)
    case invalidAddress(String)
    case collision(String, UInt16)

    var description: String {
        switch self {
        case let .bindFailed(bind, port, code):
            return "cannot bind \(bind):\(port): \(String(cString: strerror(code)))"
        case let .invalidAddress(value):
            return "invalid IP address \(value)"
        case let .collision(bind, port):
            return "host bind \(bind):\(port) is already in use"
        }
    }
}

/// Userspace TCP proxy: host loopback → guest IP (Alpha port forwards).
final class PortForwardProxy: @unchecked Sendable {
    static let backendConnectTimeout: TimeInterval = 5
    private let lock = NSLock()
    private var listeners: [String: Listener] = [:]

    /// Test hook: open proxied sessions across all listeners.
    var sessionCount: Int {
        lock.withLock { listeners.values.reduce(0) { $0 + $1.sessionCount } }
    }

    func ensure(_ desired: [PortForwardRecord]) throws -> [PortForwardRecord] {
        lock.lock()
        defer { lock.unlock() }

        let desiredKeys = Set(desired.map(\.key))
        for key in listeners.keys where !desiredKeys.contains(key) {
            listeners.removeValue(forKey: key)?.close()
        }

        var active: [PortForwardRecord] = []
        for record in desired {
            if let existing = listeners[record.key], existing.matches(record) {
                active.append(record)
                continue
            }
            listeners.removeValue(forKey: record.key)?.close()
            let listener = try Listener(record: record)
            listeners[record.key] = listener
            active.append(record)
        }
        return active.sorted { $0.hostPort < $1.hostPort }
    }

    func list() -> [PortForwardRecord] {
        lock.withLock {
            listeners.values.map(\.record).sorted { $0.hostPort < $1.hostPort }
        }
    }

    func purge(project: String, stack: String) {
        lock.lock()
        defer { lock.unlock() }
        let keys = listeners.compactMap { key, listener -> String? in
            listener.record.project == project && listener.record.stack == stack ? key : nil
        }
        for key in keys {
            listeners.removeValue(forKey: key)?.close()
        }
    }

    func purge(vmID: String) {
        lock.lock()
        defer { lock.unlock() }
        let keys = listeners.compactMap { key, listener -> String? in
            listener.record.vmID == vmID ? key : nil
        }
        for key in keys {
            listeners.removeValue(forKey: key)?.close()
        }
    }

    func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        for key in Array(listeners.keys) {
            listeners.removeValue(forKey: key)?.close()
        }
    }

    private final class Listener: @unchecked Sendable {
        let record: PortForwardRecord
        private let fd: Int32
        private let queue: DispatchQueue
        private var source: DispatchSourceRead?
        private var sessions: [UUID: Session] = [:]
        private let sessionLock = NSLock()

        init(record: PortForwardRecord) throws {
            self.record = record
            let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard sock >= 0 else {
                throw PortProxyError.bindFailed(record.bind, record.hostPort, errno)
            }
            var yes: Int32 = 1
            setsockopt(
                sock,
                SOL_SOCKET,
                SO_REUSEADDR,
                &yes,
                socklen_t(MemoryLayout.size(ofValue: yes))
            )
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = record.hostPort.bigEndian
            guard inet_pton(AF_INET, record.bind, &addr.sin_addr) == 1 else {
                Darwin.close(sock)
                throw PortProxyError.invalidAddress(record.bind)
            }
            let bindResult = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindResult == 0 else {
                let code = errno
                Darwin.close(sock)
                if code == EADDRINUSE {
                    throw PortProxyError.collision(record.bind, record.hostPort)
                }
                throw PortProxyError.bindFailed(record.bind, record.hostPort, code)
            }
            guard Darwin.listen(sock, 32) == 0 else {
                let code = errno
                Darwin.close(sock)
                throw PortProxyError.bindFailed(record.bind, record.hostPort, code)
            }
            fd = sock
            queue = DispatchQueue(label: "vzctl.port.\(record.key)")
            let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: queue)
            source.setEventHandler { [weak self] in
                self?.acceptOne()
            }
            source.setCancelHandler {
                Darwin.close(sock)
            }
            self.source = source
            source.resume()
        }

        var sessionCount: Int { sessionLock.withLock { sessions.count } }

        func matches(_ other: PortForwardRecord) -> Bool {
            record.bind == other.bind
                && record.hostPort == other.hostPort
                && record.guestIP == other.guestIP
                && record.guestPort == other.guestPort
        }

        func close() {
            source?.cancel()
            source = nil
            sessionLock.lock()
            let values = Array(sessions.values)
            sessions.removeAll()
            sessionLock.unlock()
            for session in values {
                session.close()
            }
        }

        private func acceptOne() {
            let client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else { return }
            var noSigPipe: Int32 = 1
            setsockopt(
                client,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size)
            )
            do {
                let backend = try connectBackend()
                let session = Session(client: client, backend: backend) { [weak self] id in
                    self?.sessionLock.lock()
                    self?.sessions.removeValue(forKey: id)
                    self?.sessionLock.unlock()
                }
                sessionLock.lock()
                sessions[session.id] = session
                sessionLock.unlock()
                session.start()
            } catch {
                Darwin.close(client)
            }
        }

        private func connectBackend() throws -> Int32 {
            let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard sock >= 0 else {
                throw PortProxyError.bindFailed(record.guestIP, record.guestPort, errno)
            }
            var noSigPipe: Int32 = 1
            setsockopt(
                sock,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size)
            )
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = record.guestPort.bigEndian
            guard inet_pton(AF_INET, record.guestIP, &addr.sin_addr) == 1 else {
                Darwin.close(sock)
                throw PortProxyError.invalidAddress(record.guestIP)
            }
            // Bounded connect: an unreachable guest must not stall the accept queue
            // for the kernel's ~75 s SYN timeout.
            let code = connectWithTimeout(sock, &addr, timeout: PortForwardProxy.backendConnectTimeout)
            guard code == 0 else {
                Darwin.close(sock)
                throw PortProxyError.bindFailed(record.guestIP, record.guestPort, code)
            }
            return sock
        }
    }

    /// One proxied connection. Cancel handlers capture the descriptor values (not
    /// `self`): the session is released from `sessions` in `close()` before the
    /// asynchronous cancel handlers run, so `[weak self]` there leaked both FDs.
    final class Session: @unchecked Sendable {
        let id = UUID()
        private let client: Int32
        private let backend: Int32
        private let queue: DispatchQueue
        private var clientSource: DispatchSourceRead?
        private var backendSource: DispatchSourceRead?
        private let onClose: (UUID) -> Void
        private let lock = NSLock()
        private var closed = false
        private let closedGroup = DispatchGroup()

        init(client: Int32, backend: Int32, onClose: @escaping (UUID) -> Void) {
            self.client = client
            self.backend = backend
            self.onClose = onClose
            queue = DispatchQueue(label: "vzctl.port.session.\(id.uuidString)")
        }

        func start() {
            let clientFD = client
            let backendFD = backend
            let clientSource = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
            clientSource.setEventHandler { [weak self] in
                self?.relay(from: clientFD, to: backendFD)
            }
            closedGroup.enter()
            let group = closedGroup
            clientSource.setCancelHandler {
                Darwin.close(clientFD)
                group.leave()
            }
            let backendSource = DispatchSource.makeReadSource(fileDescriptor: backendFD, queue: queue)
            backendSource.setEventHandler { [weak self] in
                self?.relay(from: backendFD, to: clientFD)
            }
            closedGroup.enter()
            backendSource.setCancelHandler {
                Darwin.close(backendFD)
                group.leave()
            }
            lock.withLock {
                self.clientSource = clientSource
                self.backendSource = backendSource
            }
            clientSource.resume()
            backendSource.resume()
        }

        func close() {
            let sources = lock.withLock { () -> (DispatchSourceRead?, DispatchSourceRead?)? in
                guard !closed else { return nil }
                closed = true
                let sources = (clientSource, backendSource)
                clientSource = nil
                backendSource = nil
                return sources
            }
            guard let sources else { return }
            if sources.0 == nil, sources.1 == nil {
                // Never started: nothing owns the descriptors yet.
                Darwin.close(client)
                Darwin.close(backend)
            }
            sources.0?.cancel()
            sources.1?.cancel()
            onClose(id)
        }

        /// Test hook: true once both descriptors were closed.
        func waitUntilClosed(timeout: TimeInterval) -> Bool {
            closedGroup.wait(timeout: .now() + timeout) == .success
        }

        private func relay(from sourceFD: Int32, to destinationFD: Int32) {
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            let readCount = Darwin.read(sourceFD, &buffer, buffer.count)
            if readCount < 0, errno == EINTR || errno == EAGAIN { return }
            if readCount <= 0 {
                close()
                return
            }
            var written = 0
            while written < readCount {
                // Not `&buffer[written]`: that may point to a copy of one byte, and
                // the rest of the write would send whatever follows it on the stack.
                let result = buffer.withUnsafeBytes {
                    Darwin.write(destinationFD, $0.baseAddress! + written, readCount - written)
                }
                if result < 0, errno == EINTR { continue }
                if result <= 0 {
                    close()
                    return
                }
                written += result
            }
        }
    }
}

/// Nonblocking connect bounded by `timeout`; returns 0 or an errno value. The
/// socket is switched back to blocking mode on success.
func connectWithTimeout(_ sock: Int32, _ addr: inout sockaddr_in, timeout: TimeInterval) -> Int32 {
    let flags = fcntl(sock, F_GETFL)
    _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
    defer { _ = fcntl(sock, F_SETFL, flags) }
    let result = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    if result == 0 { return 0 }
    guard errno == EINPROGRESS else { return errno }
    var descriptor = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return ETIMEDOUT }
        let ready = poll(&descriptor, 1, Int32(max(1, remaining * 1_000)))
        if ready < 0 {
            if errno == EINTR { continue }
            return errno
        }
        if ready == 0 { return ETIMEDOUT }
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(sock, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else { return errno }
        return error
    }
}
