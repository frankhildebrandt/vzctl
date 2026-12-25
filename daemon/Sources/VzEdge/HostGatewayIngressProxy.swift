import Darwin
import Dispatch
import Foundation
import VzDaemonKit

/// TCP proxy: guest-facing host service `.253:80/:443` (+ loopback) → Caddy on unprivileged ports.
final class HostGatewayIngressProxy: @unchecked Sendable {
    typealias AcceptStreamFactory = @Sendable (Binding) throws -> DnsBindClient.TCPAcceptStream
    struct Binding: Equatable, Sendable {
        let gatewayIP: String
        let port: UInt16
        let backendHost: String
        let backendPort: UInt16

        var key: String { "\(gatewayIP):\(port)" }
    }

    /// Keep the first binding per `gatewayIP:port` so two stacks cannot double-map :80/:443.
    static func uniqueBindings(_ bindings: [Binding]) -> [Binding] {
        var seen = Set<String>()
        var unique: [Binding] = []
        for binding in bindings where seen.insert(binding.key).inserted {
            unique.append(binding)
        }
        return unique
    }

    struct EnsureResult: Sendable {
        let active: [Binding]
        let skipped: [(Binding, String)]
    }

    private let lock = NSLock()
    private var listeners: [String: Listener] = [:]
    private var cachedBindings: [Binding] = []
    private var cachedLoopbackGateways = Set<String>(["127.0.0.1"])
    private var cachedHTTPPort: UInt16 = 80
    private var cachedHTTPSPort: UInt16 = 443
    private let acceptStreamFactory: AcceptStreamFactory

    init(acceptStreamFactory: @escaping AcceptStreamFactory = {
        try DnsBindClient.openTCPAcceptStream(address: $0.gatewayIP, port: $0.port)
    }) {
        self.acceptStreamFactory = acceptStreamFactory
    }

    /// Ensures gateway listeners. Per-binding bind failures are skipped
    /// (same soft-fail pattern as DNS `.254:53`) so host loopback Caddy still starts.
    func ensure(_ desired: [Binding], forceReopen: Bool = false) -> EnsureResult {
        lock.lock()
        defer { lock.unlock() }

        let desiredKeys = Set(desired.map(\.key))
        for key in listeners.keys where !desiredKeys.contains(key) {
            listeners.removeValue(forKey: key)?.close()
        }

        var active: [Binding] = []
        var skipped: [(Binding, String)] = []
        for binding in desired {
            if !forceReopen, listeners[binding.key]?.binding == binding {
                active.append(binding)
                continue
            }
            listeners.removeValue(forKey: binding.key)?.close()
            do {
                let listener = try openListener(binding)
                listeners[binding.key] = listener
                active.append(binding)
            } catch {
                skipped.append((binding, "\(error)"))
            }
        }
        return EnsureResult(
            active: active.sorted { $0.key < $1.key },
            skipped: skipped.sorted { $0.0.key < $1.0.key }
        )
    }

    /// Ensures listeners and probes loopback reachability with short retries.
    func ensureWithProbe(
        _ desired: [Binding],
        loopbackGateways: Set<String>,
        httpPort: UInt16,
        httpsPort: UInt16
    ) -> EnsureResult {
        lock.lock()
        cachedBindings = desired
        cachedLoopbackGateways = loopbackGateways
        cachedHTTPPort = httpPort
        cachedHTTPSPort = httpsPort
        lock.unlock()

        var result = ensure(desired)
        for _ in 0 ..< 2 where !loopbackGateways.isEmpty {
            if Self.loopbackReachable(
                gateways: loopbackGateways,
                httpPort: httpPort,
                httpsPort: httpsPort
            ) {
                break
            }
            Thread.sleep(forTimeInterval: 0.2)
            result = ensure(desired, forceReopen: true)
        }
        return result
    }

    /// Re-opens cached loopback bindings when dns-bind accept streams have died.
    @discardableResult
    func repairLoopbackIfNeeded() -> Bool {
        let snapshot = lock.withLock {
            (cachedBindings, cachedLoopbackGateways, cachedHTTPPort, cachedHTTPSPort)
        }
        guard !snapshot.0.isEmpty, !snapshot.1.isEmpty else { return true }
        if Self.loopbackReachable(
            gateways: snapshot.1,
            httpPort: snapshot.2,
            httpsPort: snapshot.3
        ) {
            return true
        }
        _ = ensure(snapshot.0, forceReopen: true)
        return Self.loopbackReachable(
            gateways: snapshot.1,
            httpPort: snapshot.2,
            httpsPort: snapshot.3
        )
    }

    func loopbackHealthy() -> Bool {
        let snapshot = lock.withLock {
            (cachedLoopbackGateways, cachedHTTPPort, cachedHTTPSPort, cachedBindings.isEmpty)
        }
        guard !snapshot.3 else { return true }
        return Self.loopbackReachable(
            gateways: snapshot.0,
            httpPort: snapshot.1,
            httpsPort: snapshot.2
        )
    }

    static func loopbackReachable(
        gateways: Set<String>,
        httpPort: UInt16,
        httpsPort: UInt16
    ) -> Bool {
        guard !gateways.isEmpty else { return true }
        for gateway in gateways {
            for port in [httpPort, httpsPort] {
                if !TCPSocket.canConnect(address: gateway, port: port) { return false }
            }
        }
        return true
    }

    private func openListener(_ binding: Binding) throws -> Listener {
        var lastError: Error?
        for attempt in 0 ..< 8 {
            do {
                return try Listener(binding: binding, acceptStreamFactory: acceptStreamFactory)
            } catch {
                lastError = error
                let text = "\(error)"
                if text.contains("Address already in use")
                    || text.contains("already in use")
                    || text.contains("Resource temporarily unavailable")
                    || text.contains("EAGAIN") {
                    Thread.sleep(forTimeInterval: 0.15 + Double(attempt) * 0.05)
                    continue
                }
                throw error
            }
        }
        throw lastError ?? PortProxyError.bindFailed(binding.gatewayIP, binding.port, EADDRINUSE)
    }

    /// Writes a timestamped ingress diagnostic line to stderr (edge.error.log).
    static func log(_ message: String) {
        DaemonLog.error("ingress \(message)")
    }

    func list() -> [Binding] {
        lock.withLock {
            listeners.values.map(\.binding).sorted { $0.key < $1.key }
        }
    }

    func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        for key in Array(listeners.keys) {
            listeners.removeValue(forKey: key)?.close()
        }
        cachedBindings = []
    }

    /// Where accepted clients come from: the root helper for privileged ports,
    /// an own listener otherwise.
    private enum AcceptSource {
        case helper(DnsBindClient.TCPAcceptStream)
        case local(Int32)

        func accept() throws -> Int32 {
            switch self {
            case let .helper(stream):
                return try stream.accept()
            case let .local(descriptor):
                var client: Int32
                repeat { client = Darwin.accept(descriptor, nil, nil) } while client < 0 && errno == EINTR
                guard client >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                return client
            }
        }

        func close() {
            switch self {
            case let .helper(stream): stream.close()
            case let .local(descriptor): Darwin.close(descriptor)
            }
        }
    }

    private final class Listener: @unchecked Sendable {
        let binding: Binding
        private let acceptStreamFactory: AcceptStreamFactory
        private let sessions = TCPProxySessions()
        private let lock = NSLock()
        private var source: AcceptSource?
        private var stopped = false

        init(binding: Binding, acceptStreamFactory: @escaping AcceptStreamFactory) throws {
            self.binding = binding
            self.acceptStreamFactory = acceptStreamFactory
            source = try openSource()
            DispatchQueue(label: "vzctl.ingress.gw.\(binding.key)").async { [self] in acceptLoop() }
        }

        func close() {
            lock.withLock { stopped = true }
            retireSource()
            sessions.closeAll()
        }

        private func openSource() throws -> AcceptSource {
            DnsBind.needsPrivilege(port: binding.port)
                ? .helper(try acceptStreamFactory(binding))
                : .local(try TCPSocket.listen(address: binding.gatewayIP, port: binding.port))
        }

        /// The current source, reopened when it was lost. Nil once the listener is
        /// closed: a reopen that finishes after `close()` must not keep the port.
        private func readySource() throws -> AcceptSource? {
            let (current, isStopped) = lock.withLock { (source, stopped) }
            if isStopped { return nil }
            if let current { return current }
            let opened = try openSource()
            let adopted = lock.withLock { () -> Bool in
                if !stopped { source = opened }
                return !stopped
            }
            if adopted { return opened }
            opened.close()
            return nil
        }

        private func retireSource() {
            let retired = lock.withLock { () -> AcceptSource? in
                defer { source = nil }
                return source
            }
            retired?.close()
        }

        private func acceptLoop() {
            var backoff = 0.1
            while true {
                do {
                    guard let source = try readySource() else { return }
                    let client = try source.accept()
                    backoff = 0.1
                    handleClient(client)
                } catch {
                    if lock.withLock({ stopped }) { return }
                    HostGatewayIngressProxy.log("\(binding.key): accept source lost (\(error)); reopening")
                    retireSource()
                    Thread.sleep(forTimeInterval: backoff)
                    backoff = min(backoff * 1.5, 2.0)
                }
            }
        }

        private func handleClient(_ client: Int32) {
            SocketIO.setNoSigPipe(client)
            do {
                let backend = try TCPSocket.connect(
                    address: binding.backendHost, port: binding.backendPort, timeout: 5
                )
                sessions.open(client: client, backend: backend)
            } catch {
                HostGatewayIngressProxy.log("\(binding.key): backend connect failed (\(error)); dropping client")
                Darwin.close(client)
            }
        }
    }
}
