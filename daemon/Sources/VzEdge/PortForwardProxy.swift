import Darwin
import Dispatch
import Foundation
import VzDaemonKit

enum PortProxyError: Error, CustomStringConvertible {
    case bindFailed(String, UInt16, Int32)
    case connectFailed(String, UInt16, Int32)
    case invalidAddress(String)
    case collision(String, UInt16)

    var description: String {
        switch self {
        case let .bindFailed(bind, port, code):
            return "cannot bind \(bind):\(port): \(String(cString: strerror(code)))"
        case let .connectFailed(host, port, code):
            return "cannot connect to \(host):\(port): \(String(cString: strerror(code)))"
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

    func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        for key in Array(listeners.keys) {
            listeners.removeValue(forKey: key)?.close()
        }
    }

    private final class Listener: @unchecked Sendable {
        let record: PortForwardRecord
        private let source: DispatchSourceRead
        private let released = DispatchGroup()
        private let sessions = TCPProxySessions()

        init(record: PortForwardRecord) throws {
            self.record = record
            let descriptor = try TCPSocket.listen(address: record.bind, port: record.hostPort)
            source = DispatchSource.makeReadSource(
                fileDescriptor: descriptor,
                queue: DispatchQueue(label: "vzctl.port.\(record.key)")
            )
            source.setEventHandler { [record, sessions] in
                Self.acceptOne(on: descriptor, for: record, into: sessions)
            }
            released.enter()
            source.setCancelHandler { [released] in
                Darwin.close(descriptor)
                released.leave()
            }
            source.activate()
        }

        var sessionCount: Int { sessions.count }

        func matches(_ other: PortForwardRecord) -> Bool {
            record.bind == other.bind
                && record.hostPort == other.hostPort
                && record.guestIP == other.guestIP
                && record.guestPort == other.guestPort
        }

        /// Returns after the host port was released, so it can be bound again right away.
        func close() {
            source.cancel()
            released.wait()
            sessions.closeAll()
        }

        private static func acceptOne(
            on listener: Int32,
            for record: PortForwardRecord,
            into sessions: TCPProxySessions
        ) {
            let client = Darwin.accept(listener, nil, nil)
            guard client >= 0 else { return }
            SocketIO.setNoSigPipe(client)
            do {
                let backend = try TCPSocket.connect(
                    address: record.guestIP,
                    port: record.guestPort,
                    timeout: PortForwardProxy.backendConnectTimeout
                )
                sessions.open(client: client, backend: backend)
            } catch {
                Darwin.close(client)
            }
        }
    }
}
