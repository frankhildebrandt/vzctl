import Darwin
import Dispatch
import Foundation
import VzDaemonKit

private struct DNSPeer: Sendable {
    let storage: sockaddr_storage
    let length: socklen_t
}

private struct DNSListener {
    let source: DispatchSourceRead
    /// Left once the cancel handler closed the socket.
    let released: DispatchGroup
    /// Fixed at bind time so concurrent DispatchSource handlers cannot mis-classify
    /// guest `.0:53` sockets as the host horizon (which maps `*.svc` → 127.0.0.1).
    let horizon: DNSHorizon
}

final class DNSServer: @unchecked Sendable {
    typealias SystemResolve = @Sendable (Data, DNSQuestion) -> Data?

    private let configuration: DNSConfiguration
    private let systemResolve: SystemResolve
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "dev.vzctl.dns")
    private let resolveQueue = DispatchQueue(label: "dev.vzctl.dns.resolve", attributes: .concurrent)
    /// Caps concurrent blocking upstream resolves so a query burst cannot
    /// exhaust the GCD thread pool and starve authoritative answers.
    private let resolveSlots = DispatchSemaphore(value: 32)
    private var zone: DNSZone
    private var listeners: [String: DNSListener] = [:]
    private var desiredListeners: Set<String> = []
    private var guestContexts: [DNSGuestContext] = []
    private var hostServices: [String] = []
    private var ingressGuestAddresses: [String: [String: String]] = [:]
    private var runtimeRecords: [DNSRuntimeRecord] = []
    private var lastError: String?
    private var stopped = false

    init(
        configuration: DNSConfiguration = .environment(),
        systemResolve: @escaping SystemResolve = {
            SystemDNSResolver.resolve(request: $0, question: $1)
        }
    ) {
        self.configuration = configuration
        self.systemResolve = systemResolve
        zone = DNSZone(
            records: [:],
            wildcardRecords: [:],
            shortRecords: [:],
            ptrRecords: [:],
            hostRecords: [:],
            ingressGuestAddresses: [:],
            ingressProjects: [:],
            reverseZones: [],
            zones: [],
            ttl: min(30, max(5, configuration.ttl))
        )
    }

    func setIngressHostServices(
        hosts: [String],
        guestAddresses: [String: [String: String]] = [:]
    ) {
        lock.withLock {
            hostServices = hosts.map(DNSZoneBuilder.canonicalName)
            ingressGuestAddresses = Dictionary(
                uniqueKeysWithValues: guestAddresses.map {
                    (DNSZoneBuilder.canonicalName($0.key), $0.value)
                }
            )
        }
    }

    /// Legacy host-only ingress list; guests resolve via bridge `.1` for every host.
    func setHostServices(_ names: [String]) {
        setIngressHostServices(hosts: names)
    }

    func setRuntimeRecords(_ records: [DNSRuntimeRecord]) {
        lock.withLock { runtimeRecords = records }
    }

    @discardableResult
    func reload(snapshot: NetworkSnapshot) -> DNSHealth {
        let state = lock.withLock { (hostServices, ingressGuestAddresses, runtimeRecords) }
        let nextZone = DNSZoneBuilder.build(
            snapshot: snapshot,
            ttl: configuration.ttl,
            hostServices: state.0,
            ingressGuestAddresses: state.1,
            runtimeRecords: state.2
        )
        let contexts = snapshot.networks.compactMap { network -> DNSGuestContext? in
            guard network.runtimeState == "active", !network.isDockerBackend else { return nil }
            let gateway = IPv4CIDR.gateway(for: network.cidr)
            let hostService = IPv4CIDR.hostService(for: network.cidr)
            guard !gateway.isEmpty, !hostService.isEmpty else { return nil }
            return DNSGuestContext(
                network: network.id,
                project: network.project.map(DNSZoneBuilder.canonicalName),
                stack: network.project.map(DNSZoneBuilder.canonicalName),
                gateway: gateway,
                hostService: hostService
            )
        }
        var desired = Dictionary(uniqueKeysWithValues: contexts.map {
            (endpoint($0.gateway, configuration.guestPort), DNSHorizon.guest($0))
        })
        desired[endpoint(configuration.hostAddress, configuration.hostPort)] = .host
        let desiredKeys = Set(desired.keys)

        // Retired descriptors are closed by their cancel handlers once the last
        // event handler finished; closing them inline could hand a reused FD
        // number to an in-flight handler with the wrong horizon.
        let (toRebind, retired) = lock.withLock { () -> ([String: DNSHorizon], [DNSListener]) in
            guard !stopped else { return ([:], []) }
            zone = nextZone
            desiredListeners = desiredKeys
            guestContexts = contexts.sorted { $0.network < $1.network }
            lastError = nil

            var retired: [DNSListener] = []
            for key in listeners.keys where !desiredKeys.contains(key) {
                if let listener = listeners.removeValue(forKey: key) { retired.append(listener) }
            }
            var toRebind: [String: DNSHorizon] = [:]
            for (key, horizon) in desired {
                if let existing = listeners[key], existing.horizon == horizon {
                    continue
                }
                if let listener = listeners.removeValue(forKey: key) { retired.append(listener) }
                toRebind[key] = horizon
            }
            return (toRebind, retired)
        }

        // Outside the zone lock, which in-flight UDP handlers need: a retired socket
        // must be gone before its endpoint is bound again, and dns-bind RPCs block.
        for listener in retired { listener.source.cancel() }
        for listener in retired { listener.released.wait() }
        var created: [String: DNSListener] = [:]
        var bindErrors: [String] = []
        for key in toRebind.keys.sorted() {
            guard let horizon = toRebind[key] else { continue }
            do {
                created[key] = try makeListener(endpoint: key, horizon: horizon)
            } catch {
                bindErrors.append("\(key): \(error)")
            }
        }
        lock.withLock {
            guard !stopped else {
                for listener in created.values {
                    listener.source.cancel()
                }
                return
            }
            for (key, listener) in created {
                listeners[key] = listener
            }
            if !bindErrors.isEmpty {
                lastError = bindErrors.joined(separator: "; ")
            }
        }
        return health()
    }

    func health() -> DNSHealth {
        let snapshot = lock.withLock {
            (
                listeners.keys.sorted(),
                desiredListeners,
                zone.records.values.reduce(0) { $0 + $1.count },
                zone.zones.count,
                zone.ttl,
                lastError
            )
        }
        let hostEndpoint = endpoint(configuration.hostAddress, configuration.hostPort)
        let probeError = snapshot.0.contains(hostEndpoint) ? probeHostListener() : nil
        let combinedError = [snapshot.5, probeError]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "; ")
        let lastErrorValue = combinedError.isEmpty ? nil : combinedError
        return DNSHealth(
            ok: !stopped && Set(snapshot.0) == snapshot.1 && lastErrorValue == nil,
            listeners: snapshot.0,
            records: snapshot.2,
            zones: snapshot.3,
            ttl: snapshot.4,
            upstream: configuration.upstream,
            lastError: lastErrorValue
        )
    }

    /// Debug/resolve helper: return A-addresses for both horizons from the live zone.
    func lookup(_ name: String, network: String? = nil) -> (host: [String]?, guest: [String]?) {
        let state = lock.withLock { (zone, guestContexts) }
        let contexts = state.1.filter { network == nil || $0.network == network }
        let guest = contexts
            .compactMap { state.0.addresses(for: name, horizon: .guest($0)) }
            .flatMap { $0 }
        let uniqueGuest = Array(Set(guest)).sorted()
        return (
            state.0.addresses(for: name, horizon: .host),
            uniqueGuest.isEmpty ? nil : uniqueGuest
        )
    }

    func shutdown() {
        let current: [DNSListener] = lock.withLock {
            guard !stopped else { return [] }
            stopped = true
            desiredListeners.removeAll()
            let values = Array(listeners.values)
            listeners.removeAll()
            return values
        }
        for listener in current {
            // Cancel handler owns the close (see adoptListener).
            listener.source.cancel()
        }
    }

    /// Verify the host DNS listener responds on the wire (catches stale UDP sockets).
    private func probeHostListener() -> String? {
        var lastError: String?
        for attempt in 0 ..< 3 {
            if let error = probeHostListenerOnce() {
                lastError = error
                if attempt < 2 {
                    usleep(100_000)
                }
                continue
            }
            return nil
        }
        return lastError
    }

    private func probeHostListenerOnce() -> String? {
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else {
            return "host DNS probe socket: \(String(cString: strerror(errno)))"
        }
        defer { Darwin.close(descriptor) }

        // Short probe timeout: health() runs synchronously in RPC handlers and
        // must not stall callers for seconds when the listener is dead.
        var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
        setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = configuration.hostPort.bigEndian
        guard inet_pton(AF_INET, configuration.hostAddress, &address.sin_addr) == 1 else {
            return "host DNS probe address is invalid"
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            return "host DNS probe connect: \(String(cString: strerror(errno)))"
        }

        let request = DNSWireCodec.dnsProbeQuery()
        let sent = request.withUnsafeBytes { bytes in
            Darwin.send(descriptor, bytes.baseAddress, request.count, 0)
        }
        guard sent == request.count else {
            return "host DNS probe send: \(String(cString: strerror(errno)))"
        }

        var buffer = [UInt8](repeating: 0, count: 512)
        let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
        guard count >= DNSWireCodec.dnsHeaderLength else {
            return "host DNS probe receive: \(String(cString: strerror(errno)))"
        }
        return nil
    }

    private func makeListener(endpoint value: String, horizon: DNSHorizon) throws -> DNSListener {
        guard let parsed = parseEndpoint(value) else {
            throw DNSError.invalidEndpoint(value)
        }
        let bindPort: UInt16
        switch horizon {
        case .host:
            bindPort = parsed.port
        case .guest:
            bindPort = configuration.guestBackendPort
        }
        if DnsBind.needsPrivilege(port: bindPort) {
            let descriptor = try DnsBindClient.bindUDP(
                address: parsed.address,
                port: bindPort
            )
            do {
                return try adoptListener(horizon: horizon, descriptor: descriptor)
            } catch {
                Darwin.close(descriptor)
                throw error
            }
        }
        return try bindListenerLocally(
            endpoint: endpoint(parsed.address, bindPort),
            address: parsed.address,
            port: bindPort,
            horizon: horizon
        )
    }

    private func bindListenerLocally(
        endpoint value: String,
        address: String,
        port: UInt16,
        horizon: DNSHorizon
    ) throws -> DNSListener {
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { throw DNSError.system("socket", errno) }
        do {
            // SO_REUSEADDR required alongside mDNSResponder *:53 (see DnsBind UDP note).
            var reuse: Int32 = 1
            setsockopt(
                descriptor,
                SOL_SOCKET,
                SO_REUSEADDR,
                &reuse,
                socklen_t(MemoryLayout<Int32>.size)
            )
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else {
                throw DNSError.invalidEndpoint(value)
            }
            let result = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard result == 0 else { throw DNSError.system("bind \(value)", errno) }
            return try adoptListener(horizon: horizon, descriptor: descriptor)
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    private func adoptListener(horizon: DNSHorizon, descriptor: Int32) throws -> DNSListener {
        try setNonBlocking(descriptor)
        let source = DispatchSource.makeReadSource(
            fileDescriptor: descriptor,
            queue: queue
        )
        // Capture horizon by value on the listener; do not re-derive from endpoint
        // strings inside the handler.
        source.setEventHandler { [weak self, horizon, descriptor] in
            self?.receive(on: descriptor, horizon: horizon)
        }
        // The cancel handler owns the close: cancel() is asynchronous, so an
        // inline close could recycle the FD number into a fresh listener while
        // the old event handler still reads from it.
        let released = DispatchGroup()
        released.enter()
        source.setCancelHandler {
            Darwin.close(descriptor)
            released.leave()
        }
        source.resume()
        return DNSListener(source: source, released: released, horizon: horizon)
    }

    private func receive(on descriptor: Int32, horizon: DNSHorizon) {
        while true {
            var buffer = [UInt8](repeating: 0, count: 65_535)
            var peer = sockaddr_storage()
            var peerLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &peer) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.recvfrom(descriptor, &buffer, buffer.count, 0, $0, &peerLength)
                }
            }
            if count < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                return
            }
            guard count > 0 else { break }
            let request = Data(buffer.prefix(Int(count)))
            // Never answer responses (QR=1) or runt packets: replying to spoofed
            // responses enables reflection loops between resolvers.
            guard Self.isQuery(request) else { continue }
            let peerCopy = DNSPeer(storage: peer, length: peerLength)
            if requiresUpstream(request, horizon: horizon) {
                resolveUpstream(to: peerCopy, on: descriptor, request: request, horizon: horizon)
            } else {
                reply(to: peerCopy, on: descriptor, request: request, horizon: horizon)
            }
        }
    }

    /// Answer via the (blocking) upstream path off the listener queue. The
    /// listener FD may be retired and its number reused while the resolve
    /// blocks, so the async reply goes out on a private dup of the socket.
    private func resolveUpstream(
        to peer: DNSPeer,
        on descriptor: Int32,
        request: Data,
        horizon: DNSHorizon
    ) {
        guard resolveSlots.wait(timeout: .now()) == .success else {
            send(DNSWireCodec.errorResponse(request, responseCode: 2), to: peer, on: descriptor)
            return
        }
        let duplicated = Darwin.dup(descriptor)
        guard duplicated >= 0 else {
            resolveSlots.signal()
            send(DNSWireCodec.errorResponse(request, responseCode: 2), to: peer, on: descriptor)
            return
        }
        resolveQueue.async { [self] in
            defer {
                Darwin.close(duplicated)
                resolveSlots.signal()
            }
            reply(to: peer, on: duplicated, request: request, horizon: horizon)
        }
    }

    private func reply(
        to peer: DNSPeer,
        on descriptor: Int32,
        request: Data,
        horizon: DNSHorizon
    ) {
        let responseData = makeResponse(for: request, horizon: horizon)
        guard !responseData.isEmpty else { return }
        send(responseData, to: peer, on: descriptor)
    }

    private func send(_ data: Data, to peer: DNSPeer, on descriptor: Int32) {
        guard !data.isEmpty else { return }
        var peerStorage = peer.storage
        let peerLength = peer.length
        _ = data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &peerStorage) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(
                        descriptor,
                        bytes.baseAddress,
                        data.count,
                        0,
                        $0,
                        peerLength
                    )
                }
            }
        }
    }

    private func requiresUpstream(_ request: Data, horizon: DNSHorizon) -> Bool {
        guard let question = DNSWireCodec.parseQuestion(request) else { return false }
        let snapshot = lock.withLock { zone }
        return !snapshot.isAuthoritative(for: question.name, horizon: horizon)
    }

    private func setNonBlocking(_ descriptor: Int32) throws {
        let flags = fcntl(descriptor, F_GETFL, 0)
        guard flags >= 0 else { throw DNSError.system("fcntl F_GETFL", errno) }
        guard fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw DNSError.system("fcntl O_NONBLOCK", errno)
        }
    }

    func makeResponse(for request: Data, horizon: DNSHorizon = .host) -> Data {
        response(for: request, horizon: horizon)
    }

    /// A DNS query: full header present and the QR bit (response flag) clear.
    static func isQuery(_ packet: Data) -> Bool {
        guard let flags = DNSWireCodec.readUInt16(packet, 2),
              packet.count >= DNSWireCodec.dnsHeaderLength
        else { return false }
        return flags & 0x8000 == 0
    }

    /// Empty data means "send nothing" (responses, runt packets).
    func response(for request: Data, horizon: DNSHorizon = .host) -> Data {
        guard Self.isQuery(request) else { return Data() }
        guard let question = DNSWireCodec.parseQuestion(request) else {
            return DNSWireCodec.errorResponse(request, responseCode: 1)
        }
        let snapshot = lock.withLock { zone }
        if snapshot.isAuthoritative(for: question.name, horizon: horizon) {
            if question.type == 1,
               question.dnsClass == 1,
               let addresses = snapshot.addresses(for: question.name, horizon: horizon)
            {
                return DNSWireCodec.authoritativeResponse(
                    request,
                    question: question,
                    addresses: addresses,
                    ttl: snapshot.ttl
                )
            }
            if question.type == 12,
               question.dnsClass == 1,
               let names = snapshot.ptrNames(for: question.name)
            {
                return DNSWireCodec.authoritativePTRResponse(
                    request,
                    question: question,
                    names: names,
                    ttl: snapshot.ttl
                )
            }
            let exists = snapshot.addresses(for: question.name, horizon: horizon) != nil
                || snapshot.ptrNames(for: question.name) != nil
            return DNSWireCodec.authoritativeResponse(
                request,
                question: question,
                addresses: [],
                ttl: snapshot.ttl,
                responseCode: exists ? 0 : 3,
                authorityZone: snapshot.authorityZone(for: question.name)
            )
        }
        if configuration.upstream == "system" {
            return systemResolve(request, question)
                ?? DNSWireCodec.errorResponse(request, responseCode: 2)
        }
        return forward(request) ?? DNSWireCodec.errorResponse(request, responseCode: 2)
    }

    private func forward(_ request: Data) -> Data? {
        for upstream in upstreamEndpoints() {
            guard let parsed = parseEndpoint(upstream) else { continue }
            let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard descriptor >= 0 else { continue }
            defer { Darwin.close(descriptor) }

            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(
                descriptor,
                SOL_SOCKET,
                SO_RCVTIMEO,
                &timeout,
                socklen_t(MemoryLayout<timeval>.size)
            )
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = parsed.port.bigEndian
            guard inet_pton(AF_INET, parsed.address, &address.sin_addr) == 1 else { continue }
            // connect() lets the kernel drop datagrams from foreign peers.
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { continue }
            let sent = request.withUnsafeBytes { bytes in
                Darwin.send(descriptor, bytes.baseAddress, request.count, 0)
            }
            guard sent == request.count else { continue }
            let requestID = DNSWireCodec.readUInt16(request, 0)
            var response = [UInt8](repeating: 0, count: 65_535)
            while true {
                let count = Darwin.recv(descriptor, &response, response.count, 0)
                guard count >= DNSWireCodec.dnsHeaderLength else { break }
                let data = Data(response.prefix(Int(count)))
                // Ignore replies whose transaction ID does not match the query.
                if DNSWireCodec.readUInt16(data, 0) == requestID {
                    return data
                }
            }
        }
        return nil
    }

    private func upstreamEndpoints() -> [String] {
        configuration.upstream
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .map { $0.contains(":") ? $0 : endpoint($0, 53) }
    }
}

private enum DNSError: Error, CustomStringConvertible {
    case invalidEndpoint(String)
    case system(String, Int32)

    var description: String {
        switch self {
        case let .invalidEndpoint(value):
            return "invalid DNS endpoint: \(value)"
        case let .system(operation, code):
            return "\(operation): \(String(cString: strerror(code)))"
        }
    }
}

private func endpoint(_ address: String, _ port: UInt16) -> String {
    "\(address):\(port)"
}

private func parseEndpoint(_ value: String) -> (address: String, port: UInt16)? {
    guard let separator = value.lastIndex(of: ":"),
          let port = UInt16(value[value.index(after: separator)...])
    else {
        return nil
    }
    let address = String(value[..<separator])
    guard DNSWireCodec.ipv4Bytes(address) != nil else { return nil }
    return (address, port)
}
