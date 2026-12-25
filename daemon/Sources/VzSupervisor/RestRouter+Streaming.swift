import Darwin
import Foundation
import VzDaemonKit

/// Connection takeover routes: SSE event/job-log streams and guest service proxying.
extension RestRouter {
    // MARK: - Streaming

    func streamEvents(request: RestHTTPRequest, client: Int32) {
        guard let server else {
            sendError(500, .internalError, "no server", to: client)
            return
        }
        guard let filter = try? EventFilter(request.query["filter"]) else {
            sendError(400, .badRequest, "invalid filter", to: client)
            return
        }

        guard SocketIO.writeAll(Self.ssePreamble, to: client) else { return }
        // Long-lived stream: no request read timeout; bounded writes.
        SocketIO.setReceiveTimeout(client, seconds: 0)
        SocketIO.setSendTimeout(client, seconds: 5)

        // Event frames are written by the subscriber's own queue (never on the
        // emitter thread); heartbeats share the write lock so frames never interleave.
        let writeLock = NSLock()
        let handlerId = server.events.add(
            filter: filter,
            onDrop: { Darwin.shutdown(client, SHUT_RDWR) },
            deliver: { _, encodedLine in
                let frame = Data("data: ".utf8) + encodedLine + Data("\n".utf8)
                return writeLock.withLock { SocketIO.writeAll(frame, to: client) }
            }
        )
        defer { server.events.remove(handlerId) }
        Self.waitForHangup(client, heartbeat: Self.sseHeartbeatInterval) {
            writeLock.withLock { SocketIO.writeAll(Self.sseHeartbeat, to: client) }
        }
    }

    static let sseHeartbeatInterval: TimeInterval = 15
    static let sseHeartbeat = Data(": keepalive\n\n".utf8)
    static let ssePreamble = Data(
        """
        HTTP/1.1 200 OK\r
        Content-Type: text/event-stream\r
        Cache-Control: no-cache\r
        Connection: keep-alive\r
        \r

        """.utf8
    )

    /// Blocks until the SSE client hangs up; sends a comment heartbeat whenever the
    /// connection was idle for `heartbeat` seconds (stops when a write fails).
    static func waitForHangup(_ client: Int32, heartbeat: TimeInterval, sendHeartbeat: () -> Bool) {
        var descriptor = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
        var byte = [UInt8](repeating: 0, count: 256)
        while true {
            descriptor.revents = 0
            let ready = Darwin.poll(&descriptor, 1, Int32(heartbeat * 1_000))
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            if ready == 0 {
                guard sendHeartbeat() else { return }
                continue
            }
            let count = Darwin.read(client, &byte, byte.count)
            if count < 0, errno == EINTR || errno == EAGAIN { continue }
            if count <= 0 { return }
        }
    }

    func streamJobLog(jobId: String, client: Int32) {
        guard jobs.get(jobId) != nil else {
            sendError(404, .notFound, "job not found", to: client)
            return
        }
        guard SocketIO.writeAll(Self.ssePreamble, to: client) else { return }
        SocketIO.setSendTimeout(client, seconds: 5)

        var cursor = 0
        var lastWrite = Date()
        while let tail = jobs.logTail(jobId, from: cursor) {
            cursor = tail.next
            if !tail.lines.isEmpty {
                let frames = tail.lines.map { "data: \($0)\n\n" }.joined()
                guard SocketIO.writeAll(Data(frames.utf8), to: client) else { return }
                lastWrite = Date()
            }
            if tail.status == .succeeded || tail.status == .failed {
                let done = Data("event: done\ndata: \(tail.status.rawValue)\n\n".utf8)
                _ = SocketIO.writeAll(done, to: client)
                return
            }
            if Date().timeIntervalSince(lastWrite) >= Self.sseHeartbeatInterval {
                guard SocketIO.writeAll(Self.sseHeartbeat, to: client) else { return }
                lastWrite = Date()
            }
            if SocketIO.peerClosed(client) { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    /// Answers a request that cannot be taken over as a stream.
    private func sendError(_ status: Int, _ code: RestErrorCode, _ message: String, to client: Int32) {
        let response = (try? RestHTTPResponse.error(status, code: code, message: message))
            ?? RestHTTPResponse.text(status, message)
        _ = SocketIO.writeAll(RestHTTP.encodeResponse(response), to: client)
    }

    func proxyGuestService(
        vmId: String,
        name: String,
        method: String,
        rest: [String],
        request: RestHTTPRequest
    ) throws -> RestHTTPResponse {
        let path = guestServicePath(rest: rest, query: request.query)
        var params: [String: JSONValue] = [
            "vm_id": .string(vmId),
            "name": .string(name),
            "method": .string(method),
            "path": .string(path),
        ]
        if !request.body.isEmpty {
            params["body_b64"] = .string(request.body.base64EncodedString())
        }
        let result: JSONValue
        do {
            result = try rpcResult("vm.agent.services.http", params: .object(params))
        } catch let error as RestRouteError where error.message.contains("service not found") {
            throw RestRouteError(404, .notFound, error.message)
        }
        guard case let .object(obj) = result else {
            throw RestRouteError(502, .internalError, "invalid guest service response")
        }
        // A capped body is invalid JSON for the caller; never pass it on as 200.
        if case .bool(true)? = obj["truncated"] {
            throw RestRouteError(502, .internalError, "guest service response exceeds the agent body cap")
        }
        let status = obj["status"]?.intValue ?? 200
        var headers: [String: String] = [:]
        if case let .object(raw)? = obj["headers"] {
            for (key, value) in raw {
                if case let .string(string) = value {
                    headers[key] = string
                }
            }
        }
        var body = Data()
        if case let .string(encoded)? = obj["body_b64"], let decoded = Data(base64Encoded: encoded) {
            body = decoded
        }
        return RestHTTPResponse(status: status, headers: headers, body: body)
    }

    func streamGuestServiceLogs(
        vmId: String,
        name: String,
        request: RestHTTPRequest,
        client: Int32
    ) {
        let path = guestServicePath(rest: ["api", "logs", "sse"], query: request.query)
        let params: JSONValue = .object([
            "vm_id": .string(vmId),
            "name": .string(name),
            "method": .string("GET"),
            "path": .string(path),
        ])
        let result: JSONValue
        do {
            result = try rpcResult("vm.agent.services.stream", params: params)
        } catch {
            sendError(502, .internalError, String(describing: error), to: client)
            return
        }
        guard case let .object(obj) = result, case let .string(socket)? = obj["socket"] else {
            sendError(502, .internalError, "guest service stream missing socket", to: client)
            return
        }
        var contentType = "text/event-stream"
        if case let .string(value)? = obj["content_type"], !value.isEmpty {
            contentType = value
        }
        let preamble = Data(
            """
            HTTP/1.1 200 OK\r
            Content-Type: \(contentType)\r
            Cache-Control: no-cache\r
            Connection: keep-alive\r
            \r

            """.utf8
        )
        guard SocketIO.writeAll(preamble, to: client) else { return }
        Self.copyUnixSocket(path: socket, to: client)
    }

    /// Re-encodes the decoded route for the guest; reserved characters inside a
    /// segment, key or value must not turn into separators there.
    func guestServicePath(rest: [String], query: [String: String]) -> String {
        let unreserved = CharacterSet(charactersIn: "-._~").union(
            CharacterSet(charactersIn: "A"..."Z").union(CharacterSet(charactersIn: "a"..."z"))
                .union(CharacterSet(charactersIn: "0"..."9"))
        )
        func escaped(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
        }
        let path = rest.map { "/" + escaped($0) }.joined()
        guard !query.isEmpty else { return path }
        let pairs = query.sorted { $0.key < $1.key }.map { "\(escaped($0.key))=\(escaped($0.value))" }
        return path + "?" + pairs.joined(separator: "&")
    }

    /// Copies the helper's one-shot stream until either side hangs up. A quiet
    /// stream must notice the client leaving, otherwise every closed log view
    /// would keep a thread, both sockets and the guest follower alive.
    static func copyUnixSocket(path: String, to client: Int32) {
        let source = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard source >= 0 else { return }
        defer { Darwin.close(source) }
        guard SocketIO.withUnixAddress(path: path, { Darwin.connect(source, $0, $1) }) == 0 else { return }
        var descriptors = [
            pollfd(fd: source, events: Int16(POLLIN), revents: 0),
            pollfd(fd: client, events: Int16(POLLIN), revents: 0),
        ]
        var buffer = [UInt8](repeating: 0, count: 32_768)
        while true {
            if Darwin.poll(&descriptors, 2, -1) < 0 {
                if errno == EINTR { continue }
                return
            }
            if descriptors[1].revents != 0, Darwin.read(client, &buffer, buffer.count) <= 0 { return }
            if descriptors[0].revents != 0 {
                let count = Darwin.read(source, &buffer, buffer.count)
                guard count > 0, SocketIO.writeAll(Data(buffer[0..<count]), to: client) else { return }
            }
        }
    }
}
