import Darwin
import Foundation

public enum UDSJSONRPCServerError: Error, CustomStringConvertible, Equatable {
    case system(String, Int32)
    case socketInUse(String)
    case socketPathTooLong(String)

    public var description: String {
        switch self {
        case let .system(operation, code):
            return "\(operation): \(String(cString: strerror(code)))"
        case let .socketInUse(path):
            return "a daemon already listens at \(path)"
        case let .socketPathTooLong(path):
            return "Unix socket path is too long: \(path)"
        }
    }
}

/// A newline-framed JSON-RPC server on a user-only Unix domain socket.
///
/// Shared by `vz-supervisor`, `vz-edge`, `vz-net` and `vz-helper` so every daemon
/// gets the same peer-UID check, read/send timeouts, line caps and connection cap.
public final class UDSJSONRPCServer: @unchecked Sendable {
    public struct Options: Sendable {
        /// Peer UIDs allowed to talk to the socket (default: the daemon's euid).
        public var allowedPeerUIDs: Set<uid_t>
        /// Maximum bytes of a single request line (without newline).
        public var maxLineBytes: Int
        /// `SO_RCVTIMEO` while waiting for (the rest of) a request line.
        public var readTimeout: TimeInterval
        /// `SO_SNDTIMEO` for responses.
        public var sendTimeout: TimeInterval
        /// Concurrent connections; further clients are closed immediately.
        public var maxConnections: Int
        /// Answer at most one request per connection (helper control protocol).
        public var singleRequest: Bool
        public var listenBacklog: Int32
        /// Unlink a stale socket only after a connect probe fails.
        public var probeExistingSocket: Bool

        public init(
            allowedPeerUIDs: Set<uid_t> = [geteuid()],
            maxLineBytes: Int = 16 * 1_048_576,
            readTimeout: TimeInterval = 300,
            sendTimeout: TimeInterval = 30,
            maxConnections: Int = 256,
            singleRequest: Bool = false,
            listenBacklog: Int32 = 32,
            probeExistingSocket: Bool = true
        ) {
            self.allowedPeerUIDs = allowedPeerUIDs
            self.maxLineBytes = maxLineBytes
            self.readTimeout = readTimeout
            self.sendTimeout = sendTimeout
            self.maxConnections = maxConnections
            self.singleRequest = singleRequest
            self.listenBacklog = listenBacklog
            self.probeExistingSocket = probeExistingSocket
        }
    }

    /// What the server does after a request line was handled.
    public enum Reply: Sendable {
        /// Write the response and keep reading (unless `singleRequest`).
        case respond(JSONRPCResponse)
        /// Nothing to write (notification); keep reading.
        case none
        /// The handler owned the connection (e.g. an event stream) and is done with it.
        case close
    }

    /// Per-connection handle passed to handlers.
    public struct Connection: Sendable {
        public let fd: Int32

        /// Long-lived streams (event subscriptions) must not inherit the request
        /// read timeout, otherwise idle subscribers would be dropped.
        public func clearReadTimeout() {
            SocketIO.setReceiveTimeout(fd, seconds: 0)
        }

        @discardableResult
        public func write(_ data: Data) -> Bool { SocketIO.writeAll(data, to: fd) }

        @discardableResult
        public func write(_ response: JSONRPCResponse) -> Bool {
            guard let encoded = try? JSONRPCFraming.encode(response) else { return false }
            return SocketIO.writeAll(encoded, to: fd)
        }
    }

    public typealias Handler = @Sendable (Data, Connection) -> Reply

    public let socketPath: String
    public let options: Options
    private let handler: Handler
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var ownsSocket = false
    private var activeConnections: Set<Int32> = []
    private var stopped = false

    public init(socketPath: String, options: Options = Options(), handler: @escaping Handler) {
        self.socketPath = socketPath
        self.options = options
        self.handler = handler
    }

    deinit { stop() }

    public var connectionCount: Int { lock.withLock { activeConnections.count } }

    /// Binds, chmods 0600 and listens. Does not accept yet.
    public func bindAndListen() throws {
        try prepareSocketPath()
        guard var address = SocketIO.unixAddress(path: socketPath) else {
            throw UDSJSONRPCServerError.socketPathTooLong(socketPath)
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UDSJSONRPCServerError.system("socket", errno) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            Darwin.close(fd)
            throw UDSJSONRPCServerError.system("bind \(socketPath)", code)
        }
        guard chmod(socketPath, 0o600) == 0 else {
            let code = errno
            Darwin.close(fd)
            Darwin.unlink(socketPath)
            throw UDSJSONRPCServerError.system("chmod \(socketPath)", code)
        }
        guard Darwin.listen(fd, options.listenBacklog) == 0 else {
            let code = errno
            Darwin.close(fd)
            Darwin.unlink(socketPath)
            throw UDSJSONRPCServerError.system("listen \(socketPath)", code)
        }
        lock.withLock {
            listener = fd
            ownsSocket = true
            stopped = false
        }
    }

    /// Blocking accept loop; returns after `stop()`. Every connection gets its own
    /// thread: handlers block while a client stays connected, and the shared
    /// dispatch pool would run dry far below `maxConnections`.
    public func serve() throws {
        guard let fd = lock.withLock({ listener >= 0 ? listener : nil }) else { return }
        while true {
            let client = Darwin.accept(fd, nil, nil)
            if client < 0 {
                let code = errno
                if code == EINTR || code == ECONNABORTED { continue }
                if lock.withLock({ stopped || listener != fd }) { return }
                if code == EMFILE || code == ENFILE {
                    // Out of descriptors: back off instead of spinning or dying.
                    Thread.sleep(forTimeInterval: 0.1)
                    continue
                }
                throw UDSJSONRPCServerError.system("accept", code)
            }
            let admitted = lock.withLock { () -> Bool in
                guard !stopped, activeConnections.count < options.maxConnections else {
                    return false
                }
                activeConnections.insert(client)
                return true
            }
            guard admitted else {
                Darwin.close(client)
                continue
            }
            Thread.detachNewThread { [self] in
                handle(client)
                lock.withLock { _ = activeConnections.remove(client) }
                Darwin.close(client)
            }
        }
    }

    /// `bindAndListen()` + `serve()` on a background thread.
    public func start() throws {
        try bindAndListen()
        let thread = Thread { [self] in try? serve() }
        thread.name = "uds-jsonrpc-accept"
        thread.start()
    }

    /// Closes the listener, unlinks the socket and shuts down open connections.
    public func stop() {
        let state = lock.withLock { () -> (Int32, Bool, [Int32]) in
            let state = (listener, ownsSocket, Array(activeConnections))
            listener = -1
            ownsSocket = false
            stopped = true
            return state
        }
        if state.0 >= 0 {
            Darwin.shutdown(state.0, SHUT_RDWR)
            Darwin.close(state.0)
        }
        if state.1 { Darwin.unlink(socketPath) }
        // Wake blocked readers; their dispatch block closes the descriptor.
        for client in state.2 { Darwin.shutdown(client, SHUT_RDWR) }
    }

    private func handle(_ client: Int32) {
        SocketIO.setNoSigPipe(client)
        guard let uid = SocketIO.peerUID(client), options.allowedPeerUIDs.contains(uid) else {
            return
        }
        SocketIO.setReceiveTimeout(client, seconds: options.readTimeout)
        SocketIO.setSendTimeout(client, seconds: options.sendTimeout)
        let connection = Connection(fd: client)
        var reader = LineReader(maxLineBytes: options.maxLineBytes)
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(client, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count <= 0 { return }
            reader.append(buffer, count: count)
            while let next = reader.nextLine() {
                guard case let .success(line) = next else {
                    connection.write(JSONRPCResponse(
                        error: JSONRPCError(code: -32600, message: "Request line too large"),
                        id: .null
                    ))
                    return
                }
                switch handler(line, connection) {
                case let .respond(response):
                    guard connection.write(response) else { return }
                case .none:
                    break
                case .close:
                    return
                }
                if options.singleRequest { return }
            }
        }
    }

    private func prepareSocketPath() throws {
        guard FileManager.default.fileExists(atPath: socketPath) else { return }
        if options.probeExistingSocket, var address = SocketIO.unixAddress(path: socketPath) {
            let probe = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            if probe >= 0 {
                defer { Darwin.close(probe) }
                let connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                if connected == 0 { throw UDSJSONRPCServerError.socketInUse(socketPath) }
            }
        }
        guard Darwin.unlink(socketPath) == 0 || errno == ENOENT else {
            throw UDSJSONRPCServerError.system("unlink stale socket \(socketPath)", errno)
        }
    }
}

/// Incremental newline framing with a per-line cap. Scans each byte once.
public struct LineReader: Sendable {
    public struct LineTooLong: Error, Equatable {}

    private var pending = Data()
    private var scanned = 0
    private let maxLineBytes: Int

    public init(maxLineBytes: Int) {
        self.maxLineBytes = maxLineBytes
    }

    public mutating func append(_ bytes: [UInt8], count: Int) {
        pending.append(contentsOf: bytes[0..<count])
    }

    public mutating func append(_ data: Data) {
        pending.append(data)
    }

    /// Next complete non-empty line (without `\n`), nil when more bytes are needed.
    /// Empty lines are skipped.
    public mutating func nextLine() -> Result<Data, LineTooLong>? {
        while true {
            let start = pending.startIndex
            let searchFrom = start + scanned
            guard let newline = pending[searchFrom...].firstIndex(of: 0x0A) else {
                scanned = pending.count
                if pending.count > maxLineBytes { return .failure(LineTooLong()) }
                return nil
            }
            let line = Data(pending[start..<newline])
            pending = Data(pending[(newline + 1)...])
            scanned = 0
            if line.count > maxLineBytes { return .failure(LineTooLong()) }
            if line.isEmpty { continue }
            return .success(line)
        }
    }
}
