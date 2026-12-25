import Darwin
import Dispatch
import Foundation
import VzDaemonKit

/// One proxied connection. Each direction has its own queue, so a peer that stops
/// reading never blocks the opposite direction, and idle connections hold no
/// thread. An end of stream is passed on as a half-close: the other direction
/// stays open until it ends too.
final class TCPProxySession: @unchecked Sendable {
    private let client: Int32
    private let backend: Int32
    private let onClose: @Sendable (TCPProxySession) -> Void
    private let lock = NSLock()
    private var closed = false

    /// Takes ownership of both descriptors; they are released after `start()` once both directions ended.
    init(client: Int32, backend: Int32, onClose: @escaping @Sendable (TCPProxySession) -> Void) {
        self.client = client
        self.backend = backend
        self.onClose = onClose
    }

    func start() {
        let directions = DispatchGroup()
        let queue = DispatchQueue(label: "vzctl.proxy.session")
        pump(from: client, to: backend, in: directions)
        pump(from: backend, to: client, in: directions)
        directions.notify(queue: queue) { self.release() }
    }

    /// Ends both directions; the descriptors are closed after the last handler returned.
    func close() {
        lock.withLock {
            guard !closed else { return }
            Darwin.shutdown(client, SHUT_RDWR)
            Darwin.shutdown(backend, SHUT_RDWR)
        }
    }

    private func release() {
        lock.withLock {
            closed = true
            Darwin.close(client)
            Darwin.close(backend)
        }
        onClose(self)
    }

    private func pump(from source: Int32, to destination: Int32, in directions: DispatchGroup) {
        directions.enter()
        let reader = DispatchSource.makeReadSource(
            fileDescriptor: source,
            queue: DispatchQueue(label: "vzctl.proxy.pump")
        )
        reader.setEventHandler {
            if !Self.relay(from: source, to: destination) { reader.cancel() }
        }
        reader.setCancelHandler {
            Darwin.shutdown(destination, SHUT_WR)
            Darwin.shutdown(source, SHUT_RD)
            directions.leave()
        }
        reader.activate()
    }

    /// Copies one chunk. False at the end of the stream or when a side is gone.
    private static func relay(from source: Int32, to destination: Int32) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let count = Darwin.read(source, &buffer, buffer.count)
        if count < 0, errno == EINTR || errno == EAGAIN { return true }
        return count > 0 && SocketIO.writeAll(Data(buffer[0..<count]), to: destination)
    }
}

/// Open sessions of one listener.
final class TCPProxySessions: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [ObjectIdentifier: TCPProxySession] = [:]
    private var closed = false

    var count: Int { lock.withLock { sessions.count } }

    /// Relays an accepted client; the client is dropped when the listener was closed meanwhile.
    func open(client: Int32, backend: Int32) {
        let session = TCPProxySession(client: client, backend: backend) { [weak self] session in
            self?.remove(session)
        }
        let accepted = lock.withLock { () -> Bool in
            if !closed { sessions[ObjectIdentifier(session)] = session }
            return !closed
        }
        session.start()
        if !accepted { session.close() }
    }

    func closeAll() {
        let open = lock.withLock { () -> [TCPProxySession] in
            closed = true
            return Array(sessions.values)
        }
        for session in open { session.close() }
    }

    private func remove(_ session: TCPProxySession) {
        lock.withLock { _ = sessions.removeValue(forKey: ObjectIdentifier(session)) }
    }
}
