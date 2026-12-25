import Darwin
import Foundation
import VzDaemonKit

extension SupervisorServer {
    /// Serves `events.subscribe` on a JSON-RPC connection until the client hangs up.
    /// Events are written by the subscriber's own writer queue (never under `stateLock`).
    func subscribe(_ connection: UDSJSONRPCServer.Connection, request: JSONRPCRequest) {
        let client = connection.fd
        let expression: String?
        if request.params == nil {
            expression = nil
        } else if case let .object(params)? = request.params {
            if params["filter"] == nil || params["filter"] == .null {
                expression = nil
            } else if case let .string(filter)? = params["filter"] {
                expression = filter
            } else {
                writeSubscriptionError(client, request: request)
                return
            }
        } else {
            writeSubscriptionError(client, request: request)
            return
        }

        guard let filter = try? EventFilter(expression) else {
            writeSubscriptionError(client, request: request)
            return
        }

        let response = JSONRPCResponse(
            result: .object(["ok": .bool(true), "v": .number(1)]),
            id: request.id ?? .null
        )
        guard let encoded = try? JSONRPCFraming.encode(response) else { return }
        // Long-lived stream: no idle read timeout, but a bounded send timeout so a
        // stuck reader overflows its queue instead of pinning a writer forever.
        connection.clearReadTimeout()
        SocketIO.setSendTimeout(client, seconds: 5)
        guard SocketIO.writeAll(encoded, to: client) else { return }
        let id = events.add(
            filter: filter,
            onDrop: { Darwin.shutdown(client, SHUT_RDWR) },
            deliver: { _, frame in SocketIO.writeAll(frame, to: client) }
        )
        // Wait for hangup (or shutdown by onDrop/stop), then detach before the
        // server closes the descriptor.
        var byte: UInt8 = 0
        while true {
            let count = Darwin.read(client, &byte, 1)
            if count < 0, errno == EINTR { continue }
            if count <= 0 { break }
        }
        events.remove(id)
    }

    func writeSubscriptionError(_ client: Int32, request: JSONRPCRequest) {
        let response = JSONRPCResponse(
            error: JSONRPCError(code: -32602, message: "Invalid event filter"),
            id: request.id ?? .null
        )
        if let encoded = try? JSONRPCFraming.encode(response) {
            _ = SocketIO.writeAll(encoded, to: client)
        }
    }

    /// Tells clients that a stack joined or left the registry.
    func stackRegistryChanged(_ stackID: String, change: String) {
        emit(type: "stack.registry.changed", data: ["stackId": .string(stackID), "change": .string(change)])
    }

    /// Clients read the state again after an event, so it must not come from the cache.
    func emit(type: String, data: [String: JSONValue]) {
        restRouter.statusCache.invalidate(after: type, data: data)
        let event = EventEnvelope(type: type, data: data)
        guard let encoded = try? JSONRPCFraming.encode(event) else { return }
        events.emit(event, encoded: encoded)
    }
}
