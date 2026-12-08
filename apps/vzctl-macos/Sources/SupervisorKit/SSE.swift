import Foundation

public struct SupervisorEvent: Equatable, Sendable {
    public let type: String
    public let data: String
    public let id: String?
}

extension SupervisorClient {
    /// Cancel the calling task when its window closes. The read-only snapshot runs
    /// on each connection. Incoming events are buffered while it is being loaded.
    public func subscribe(
        path: String,
        onDisconnect: @Sendable (any Error) async -> Void = { _ in },
        onSnapshot: @Sendable () async throws -> Void,
        onEvent: @Sendable (SupervisorEvent) async throws -> Void
    ) async throws {
        var retries = 0
        while true {
            try Task.checkCancellation()
            do {
                let stream = try transport.bytes(path: path)
                do {
                    try await withTaskCancellationHandler {
                        try await consume(stream, onSnapshot: onSnapshot, onEvent: onEvent)
                    } onCancel: { stream.cancel() }
                } catch {
                    await stream.close()
                    throw error
                }
                await stream.close()
                return
            } catch let failure as CallbackFailure {
                throw failure.cause
            } catch {
                try Task.checkCancellation()
                if Self.isTransient(error) { await onDisconnect(error) }
                try await Self.waitToRetry(error, after: &retries)
            }
        }
    }

    private func consume(
        _ stream: HTTPByteStream,
        onSnapshot: @Sendable () async throws -> Void,
        onEvent: @Sendable (SupervisorEvent) async throws -> Void
    ) async throws {
        var parser = EventParser()
        var opened = false
        for try await chunk in stream.chunks {
            defer { stream.chunkConsumed() }
            try Task.checkCancellation()
            if !opened {
                // Successful headers arrive as an empty chunk, even for an idle stream.
                try await onSnapshot()
                opened = true
            }
            for event in try parser.feed(chunk) {
                try Task.checkCancellation()
                do { try await onEvent(event) } catch { throw CallbackFailure(cause: error) }
                if event.type == "done" { return }
            }
        }
        // A job log finishes with an explicit "done" event. A bare EOF requires a new snapshot.
        throw SupervisorProtocolError.streamClosed
    }
}

private struct CallbackFailure: Error {
    let cause: any Error
}

private struct EventParser {
    private static let maxBytes = 1 << 20
    private var line: [UInt8] = []
    private var skipLF = false
    private var firstLine = true
    private var type = ""
    private var id: String?
    private var dataLines: [String] = []
    private var dataSize = 0

    mutating func feed(_ chunk: Data) throws -> [SupervisorEvent] {
        var events: [SupervisorEvent] = []
        for byte in chunk {
            if skipLF {
                skipLF = false
                if byte == 10 { continue }
            }
            if byte == 13 || byte == 10 {
                skipLF = byte == 13
                if let event = try finishLine() { events.append(event) }
                line.removeAll(keepingCapacity: true)
            } else {
                guard line.count < Self.maxBytes else { throw SupervisorProtocolError.invalidEvent }
                line.append(byte)
            }
        }
        return events
    }

    private mutating func finishLine() throws -> SupervisorEvent? {
        // Decode after assembly; a multibyte scalar may span transport chunks.
        let bytes = firstLine && line.starts(with: [0xEF, 0xBB, 0xBF]) ? line.dropFirst(3) : line[...]
        firstLine = false
        if bytes.isEmpty {
            defer {
                type = ""
                dataLines.removeAll(keepingCapacity: true)
                dataSize = 0
            }
            guard !dataLines.isEmpty else { return nil }
            return SupervisorEvent(type: type.isEmpty ? "message" : type, data: dataLines.joined(separator: "\n"), id: id)
        }
        if bytes.first == 58 { return nil } // comment / keepalive
        let colon = bytes.firstIndex(of: 58) ?? bytes.endIndex
        var valueBytes = bytes.dropFirst(colon - bytes.startIndex + 1)
        if valueBytes.first == 32 { valueBytes = valueBytes.dropFirst() }
        guard let field = String(bytes: bytes[..<colon], encoding: .utf8),
              let value = String(bytes: valueBytes, encoding: .utf8) else {
            throw SupervisorProtocolError.invalidEvent
        }
        switch field {
        case "data":
            dataSize += value.utf8.count + 1
            guard dataSize <= Self.maxBytes else { throw SupervisorProtocolError.invalidEvent }
            dataLines.append(value)
        case "event": type = value
        case "id":
            if !value.utf8.contains(0) { id = value }
        default: break
        }
        return nil
    }
}
