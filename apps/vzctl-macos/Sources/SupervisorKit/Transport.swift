import CHTTPTransport
import Darwin
import Foundation

public enum SupervisorTransportError: Error, LocalizedError, Equatable, Sendable {
    case invalidEndpoint, invalidRequest, invalidToken, responseTooLarge, invalidEventStream
    case slowConsumer
    case httpStatus(Int)
    case connection(Int)

    internal var retryableConnection: Bool {
        guard case .connection(let code) = self, let code = CInt(exactly: code) else { return false }
        return vz_http_is_transient(code)
    }

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "Ungültiger lokaler Supervisor-Endpunkt."
        case .invalidRequest: "Ungültige Supervisor-Anfrage."
        case .invalidToken: "Das lokale Supervisor-Token fehlt oder ist ungültig."
        case .responseTooLarge: "Die Supervisor-Antwort überschreitet das Größenlimit."
        case .invalidEventStream: "Der Supervisor lieferte keinen Ereignisstrom."
        case .slowConsumer: "Der Ereignisstrom konnte nicht rechtzeitig gelesen werden."
        case .httpStatus(let status): "Der Supervisor antwortete mit HTTP \(status)."
        case .connection(let code): "Die Verbindung zum Supervisor ist fehlgeschlagen (\(code))."
        }
    }
}

public struct SupervisorEndpoint: Hashable, Sendable {
    fileprivate let origin: String
    fileprivate let socketPath: String?
    fileprivate let tokenFile: URL?

    static func stateDirectory(_ environment: [String: String]) -> String {
        let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        return environment["VZCTL_STATE_DIR"] ?? "\(home)/Library/Application Support/vzctl"
    }

    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Self {
        let state = stateDirectory(environment)
        let listen = (environment["VZCTL_API_LISTEN"] ?? "unix:\(state)/api.sock")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if listen.hasPrefix("unix:") {
            let path = String(listen.dropFirst(5))
            guard path.hasPrefix("/"), !path.utf8.contains(0),
                  path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path)
            else { throw SupervisorTransportError.invalidEndpoint }
            return Self(origin: "http://localhost", socketPath: path, tokenFile: nil)
        }
        guard listen.hasPrefix("tcp:"), state.hasPrefix("/"), !state.utf8.contains(0) else {
            throw SupervisorTransportError.invalidEndpoint
        }
        let authority = listen.dropFirst(4)
        guard let colon = authority.lastIndex(of: ":") else { throw SupervisorTransportError.invalidEndpoint }
        let portText = authority[authority.index(after: colon)...]
        guard portText.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = UInt16(portText), port > 0 else { throw SupervisorTransportError.invalidEndpoint }
        let host: String
        switch authority[..<colon] {
        case "127.0.0.1", "localhost": host = "127.0.0.1"
        case "[::1]", "::1": host = "[::1]"
        default: throw SupervisorTransportError.invalidEndpoint
        }
        return Self(origin: "http://\(host):\(port)", socketPath: nil,
                    tokenFile: URL(fileURLWithPath: state).appendingPathComponent("api.token"))
    }

    fileprivate func token() throws -> String? {
        guard let tokenFile else { return nil }
        let fd = open(tokenFile.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw SupervisorTransportError.invalidToken }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_size > 0, metadata.st_size <= 8192,
              let data = try? file.read(upToCount: 8193), data.count <= 8192,
              let raw = String(data: data, encoding: .utf8) else { throw SupervisorTransportError.invalidToken }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw SupervisorTransportError.invalidToken
        }
        return token
    }
}

public struct HTTPResponse: Sendable {
    public let status: Int
    public let contentType: String?
    public let body: Data
}

// The C multi handle belongs to the worker. Only cancel is called concurrently,
// using an atomic flag and curl_multi_wakeup. ARC keeps it alive for both calls.
private final class Transfer: @unchecked Sendable {
    let task: OpaquePointer
    init() throws {
        guard let task = vz_http_create() else { throw SupervisorTransportError.connection(2) }
        self.task = task
    }
    func cancel() { vz_http_cancel(task) }
    deinit { vz_http_destroy(task) }
}

private typealias StreamContinuation = AsyncThrowingStream<Data, Error>.Continuation

private final class StreamSlots: @unchecked Sendable {
    private let condition = NSCondition()
    private var available: Int
    private var cancelled = false

    init(capacity: Int) { available = capacity }

    func reserve() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while available == 0 && !cancelled { condition.wait() }
        guard !cancelled else { return false }
        available -= 1
        return true
    }

    func release() {
        condition.lock()
        available += 1
        condition.signal()
        condition.unlock()
    }

    func cancel() {
        condition.lock()
        cancelled = true
        condition.signal()
        condition.unlock()
    }
}

private struct StreamWriter: Sendable {
    let continuation: StreamContinuation
    let slots: StreamSlots
    let transfer: Transfer
}

internal struct HTTPByteStream: Sendable {
    let chunks: AsyncThrowingStream<Data, Error>
    fileprivate let writer: StreamWriter
    fileprivate let worker: DispatchGroup

    func chunkConsumed() { writer.slots.release() }

    // Call on early success/throw, even when the iterator is no longer waiting
    // in next(). A quiet supervisor may otherwise retain the connection.
    func cancel() {
        writer.transfer.cancel()
        writer.slots.cancel()
    }

    func close() async {
        cancel()
        // A cancelled iterator can return before libcurl has closed the socket.
        await withCheckedContinuation { completed in
            worker.notify(queue: .global()) { completed.resume() }
        }
    }
}

// libcurl invokes these callbacks serially on the transfer's worker queue.
private final class ResponseSink {
    let stream: StreamWriter?
    var status = 0
    var contentType: String?
    var body = Data()
    var error: (any Error)?

    init(stream: StreamWriter?) { self.stream = stream }

    func headers(status: Int, type: String?) -> Bool {
        self.status = status
        contentType = type
        guard stream != nil else { return true }
        guard status == 200 else {
            error = SupervisorTransportError.httpStatus(status)
            return false
        }
        guard type?.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces)
            .lowercased() == "text/event-stream" else {
            error = SupervisorTransportError.invalidEventStream
            return false
        }
        // The snapshot can start as soon as the subscription has been accepted.
        return yield(Data())
    }

    func consume(_ bytes: UnsafePointer<UInt8>, count: Int) -> Bool {
        if count == 0 { return true }
        if stream != nil { return yield(Data(bytes: bytes, count: count)) }
        guard count <= 16 * 1024 * 1024 - body.count else {
            error = SupervisorTransportError.responseTooLarge
            return false
        }
        body.append(bytes, count: count)
        return true
    }

    private func yield(_ data: Data) -> Bool {
        guard let stream else { return false }
        // The transfer runs on a dedicated worker. Back pressure leaves the
        // remaining bytes on the socket while a snapshot or UI update runs.
        // Cancellation wakes this worker even if the buffer is full.
        guard stream.slots.reserve(), !vz_http_cancelled(stream.transfer.task) else { return false }
        switch stream.continuation.yield(data) {
        case .enqueued: return true
        case .dropped: error = SupervisorTransportError.slowConsumer
        case .terminated: error = CancellationError()
        @unknown default: error = SupervisorTransportError.invalidEventStream
        }
        return false
    }
}

internal struct HTTPTransport: Sendable {
    let endpoint: SupervisorEndpoint

    func send(method: String, path: String, body: Data?, contentType: String?) async throws -> HTTPResponse {
        let transfer = try Transfer()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try perform(transfer, method: method, path: path, body: body,
                                    contentType: contentType, stream: nil)
                    })
                }
            }
        } onCancel: { transfer.cancel() }
    }

    func bytes(path: String) throws -> HTTPByteStream {
        let transfer = try Transfer()
        let capacity = 64
        let slots = StreamSlots(capacity: capacity)
        let (chunks, continuation) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(capacity))
        let writer = StreamWriter(continuation: continuation, slots: slots, transfer: transfer)
        continuation.onTermination = { _ in
            transfer.cancel()
            slots.cancel()
        }
        let worker = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: worker) {
            do {
                _ = try perform(transfer, method: "GET", path: path, body: nil,
                                contentType: nil, stream: writer)
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        return HTTPByteStream(chunks: chunks, writer: writer, worker: worker)
    }

    private func perform(_ transfer: Transfer, method: String, path: String, body: Data?,
                         contentType: String?, stream: StreamWriter?) throws -> HTTPResponse {
        let method = method.uppercased()
        let pathname = path.prefix(while: { $0 != "?" })
        guard ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"].contains(method),
              path.hasPrefix("/v1/"), path.utf8.count <= 8192,
              path.utf8.allSatisfy({ (33...126).contains($0) && $0 != 35 && $0 != 92 }),
              !pathname.split(separator: "/").contains(where: { $0.removingPercentEncoding == ".." }),
              (body?.count ?? 0) <= 8 * 1024 * 1024 else { throw SupervisorTransportError.invalidRequest }
        if let contentType {
            guard !contentType.isEmpty, contentType.utf8.count <= 8192,
                  contentType.utf8.allSatisfy({ (32...126).contains($0) })
            else { throw SupervisorTransportError.invalidRequest }
        }
        if vz_http_cancelled(transfer.task) { throw CancellationError() }
        let token = try endpoint.token()
        let sink = ResponseSink(stream: stream)
        let result = (body ?? Data()).withUnsafeBytes { bytes in
            vz_http_run(transfer.task, method, endpoint.origin + path, endpoint.socketPath,
                        token.map { "Authorization: Bearer " + $0 },
                        (contentType ?? body.map { _ in "application/json" }).map { "Content-Type: " + $0 },
                        bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, body != nil, stream != nil,
                        { context, status, type in
                            let sink = Unmanaged<ResponseSink>.fromOpaque(context!).takeUnretainedValue()
                            return sink.headers(status: Int(status), type: type.map { String(cString: $0) })
                        }, { context, data, count in
                            guard let data else { return count == 0 }
                            let sink = Unmanaged<ResponseSink>.fromOpaque(context!).takeUnretainedValue()
                            return sink.consume(data, count: count)
                        }, Unmanaged.passUnretained(sink).toOpaque())
        }
        if vz_http_cancelled(transfer.task) { throw CancellationError() }
        if let error = sink.error { throw error }
        guard result == 0, sink.status > 0 else { throw SupervisorTransportError.connection(Int(result)) }
        // Worker failure envelopes may be HTTP 200. Redact an echoed bearer
        // before any textual response can reach a diagnostic or the UI.
        if let token, sink.body.range(of: Data(token.utf8)) != nil,
           let text = String(data: sink.body, encoding: .utf8) {
            sink.body = Data(text.replacingOccurrences(of: token, with: "[redacted]").utf8)
        }
        return HTTPResponse(status: sink.status, contentType: sink.contentType, body: sink.body)
    }
}
