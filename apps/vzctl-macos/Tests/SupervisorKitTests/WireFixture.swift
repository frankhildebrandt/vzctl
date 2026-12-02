import Darwin
import Foundation
import Synchronization

struct WireRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

enum WireReply: Sendable {
    case close
    case bytes([Data], idle: Bool = false)

    static func http(_ status: Int, _ text: String, mime: String = "application/json") -> Self {
        let body = Data(text.utf8)
        return .bytes([Data("HTTP/1.1 \(status) Test\r\nContent-Type: \(mime)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8), body])
    }

    static func events(_ parts: [Data] = [], idle: Bool = false) -> Self {
        let head = Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\n\r\n".utf8)
        return .bytes([head] + parts, idle: idle)
    }
}

/// One private state directory and one listener per test. A request is recorded
/// before replying, including when a simulated connection loss drops the reply.
final class WireFixture: Sendable {
    enum Transport { case unix, loopback }

    let state: URL
    let listenSpec: String
    private let requestsSeen = Mutex<[WireRequest]>([])
    private let closedByPeer = Mutex(0)
    private let idle = Mutex((closed: false, sockets: [Int32: String]()))
    private let listener: any DispatchSourceRead
    private let reply: @Sendable (WireRequest, Int) -> WireReply

    var requests: [WireRequest] { requestsSeen.withLock { $0 } }
    var peerCloses: Int { closedByPeer.withLock { $0 } }
    var environment: [String: String] { ["VZCTL_STATE_DIR": state.path, "VZCTL_API_LISTEN": listenSpec] }

    init(_ transport: Transport = .unix, restarting previous: WireFixture? = nil, stateDirectory: URL? = nil,
         reply: @escaping @Sendable (WireRequest, Int) -> WireReply) throws {
        let dir = previous?.state ?? stateDirectory ?? URL(fileURLWithPath: "/tmp/vz-wire-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let fd = socket(transport == .unix ? AF_UNIX : AF_INET, SOCK_STREAM, 0)
        do {
            guard fd >= 0 else { throw Self.socketError() }
            switch transport {
            case .unix:
                let path = dir.appendingPathComponent("api.sock").path
                var address = sockaddr_un()
                address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
                address.sun_family = sa_family_t(AF_UNIX)
                withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
                try Self.bind(fd, address: &address)
                listenSpec = "unix:" + path
            case .loopback:
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
                try Self.bind(fd, address: &address)
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let status = withUnsafeMutablePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
                }
                guard status == 0 else { throw Self.socketError() }
                listenSpec = "tcp:127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
            }
            guard Darwin.listen(fd, 16) == 0 else { throw Self.socketError() }
        } catch {
            if fd >= 0 { Darwin.close(fd) }
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
        state = dir
        self.reply = reply
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "wire-fixture"))
        listener = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            // The clients block GCD workers in curl_multi_poll. Serve accepted
            // sockets independently so parallel tests can always make progress.
            Thread.detachNewThread {
                defer { Darwin.close(client) }
                self.serve(client)
            }
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
    }

    func close() {
        guard idle.withLock({ state in
            guard !state.closed else { return false }
            state.closed = true
            for fd in state.sockets.keys { Darwin.shutdown(fd, SHUT_RDWR) }
            return true
        }) else { return }
        listener.cancel()
        try? FileManager.default.removeItem(at: state)
    }

    func activeStreams(at path: String) -> Int {
        idle.withLock { $0.sockets.values.count { $0 == path } }
    }

    func send(_ bytes: Data, to path: String) {
        idle.withLock { state in
            for (fd, route) in state.sockets where route == path { _ = Self.write(bytes, to: fd) }
        }
    }

    private static func socketError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private static func bind<T>(_ fd: Int32, address: inout T) throws {
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<T>.size))
            }
        }
        guard result == 0 else { throw socketError() }
    }

    private func serve(_ fd: Int32) {
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        guard let request = Self.readRequest(fd) else { return }
        let occurrence = requestsSeen.withLock { seen in
            seen.append(request)
            return seen.filter { $0.path == request.path }.count
        }
        guard case let .bytes(parts, idle) = reply(request, occurrence) else { return }
        for (i, part) in parts.enumerated() {
            if i > 0 { Thread.sleep(forTimeInterval: 0.01) }
            guard Self.write(part, to: fd) else { return }
        }
        if idle {
            guard self.idle.withLock({ state in
                guard !state.closed else { return false }
                state.sockets[fd] = request.path
                return true
            }) else { return }
            defer { _ = self.idle.withLock { $0.sockets.removeValue(forKey: fd) } }
            var noTimeout = timeval()
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &noTimeout, socklen_t(MemoryLayout.size(ofValue: noTimeout)))
            var byte: UInt8 = 0
            let result = recv(fd, &byte, 1, 0)
            if result == 0 || (result < 0 && errno == ECONNRESET) { closedByPeer.withLock { $0 += 1 } }
        }
    }

    private static func write(_ part: Data, to fd: Int32) -> Bool {
        part.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, MSG_NOSIGNAL)
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
    }

    private static func readRequest(_ fd: Int32) -> WireRequest? {
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        func receive() -> Bool {
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else { return false }
            bytes.append(contentsOf: buffer.prefix(count))
            return true
        }
        let separator = Data("\r\n\r\n".utf8)
        while bytes.range(of: separator) == nil {
            guard bytes.count < 65536, receive() else { return nil }
        }
        guard let boundary = bytes.range(of: separator) else { return nil }
        let lines = String(decoding: bytes[..<boundary.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let fields = lines[0].split(separator: " ")
        guard fields.count == 3 else { return nil }
        var headers = [String: String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let count = Int(headers["content-length"] ?? "0") ?? 0
        guard count >= 0, count <= 65536 else { return nil }
        let end = boundary.upperBound + count
        while bytes.count < end {
            guard receive() else { return nil }
        }
        return WireRequest(method: String(fields[0]), path: String(fields[1]), headers: headers, body: bytes[boundary.upperBound..<end])
    }
}
