import Darwin
import Foundation
import VzDaemonKit

/// Connection takeover routes: SSE event/job-log streams and guest service proxying.
extension RestRouter {
    // MARK: - Streaming

    func streamEvents(request: RestHTTPRequest, client: Int32) {
        guard let server else {
            let response = (try? RestHTTPResponse.error(500, code: .internalError, message: "no server"))
                ?? RestHTTPResponse.text(500, "no server")
            _ = SocketIO.writeAll(RestHTTP.encodeResponse(response), to: client)
            return
        }
        let filterExpr = request.query["filter"]
        guard let filter = try? EventFilter(filterExpr) else {
            let response = (try? RestHTTPResponse.error(400, code: .badRequest, message: "invalid filter"))
                ?? RestHTTPResponse.text(400, "invalid filter")
            _ = SocketIO.writeAll(RestHTTP.encodeResponse(response), to: client)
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
            deliver: { envelope, _ in
                guard let encoded = try? JSONEncoder().encode(envelope),
                      let line = String(data: encoded, encoding: .utf8)
                else { return true }
                let frame = Data("data: \(line)\n\n".utf8)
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
        guard SocketIO.writeAll(Self.ssePreamble, to: client) else { return }
        SocketIO.setSendTimeout(client, seconds: 5)

        var sent = 0
        var lastWrite = Date()
        while true {
            let lines = jobs.logLines(jobId)
            if sent < lines.count {
                for line in lines[sent...] {
                    let frame = Data("data: \(line)\n\n".utf8)
                    guard SocketIO.writeAll(frame, to: client) else { return }
                }
                sent = lines.count
                lastWrite = Date()
            }
            if let job = jobs.get(jobId),
               job.status == .succeeded || job.status == .failed
            {
                let done = Data("event: done\ndata: \(job.status.rawValue)\n\n".utf8)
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
            let response = (try? RestHTTPResponse.error(
                502,
                code: .internalError,
                message: String(describing: error)
            )) ?? RestHTTPResponse.text(502, String(describing: error))
            _ = SocketIO.writeAll(RestHTTP.encodeResponse(response), to: client)
            return
        }
        guard case let .object(obj) = result, case let .string(socket)? = obj["socket"] else {
            let response = (try? RestHTTPResponse.error(
                502,
                code: .internalError,
                message: "guest service stream missing socket"
            )) ?? RestHTTPResponse.text(502, "guest service stream missing socket")
            _ = SocketIO.writeAll(RestHTTP.encodeResponse(response), to: client)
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
        copyUnixSocket(path: socket, to: client)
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

    func copyUnixSocket(path: String, to client: Int32) {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        guard let connected = SocketIO.withUnixAddress(path: path, {
            Darwin.connect(fd, $0, $1)
        }) else { return }
        guard connected == 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 32_768)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count <= 0 { return }
            let chunk = Data(buffer[0..<count])
            guard SocketIO.writeAll(chunk, to: client) else { return }
        }
    }
}
