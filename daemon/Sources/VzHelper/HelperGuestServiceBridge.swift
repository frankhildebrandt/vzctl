import Darwin
import Foundation
import VzDaemonKit

enum HelperGuestServiceBridge {
    static func start(
        params: HelperAgentRequest.ServicesHTTPParams,
        runtime: VirtualMachineRuntime,
        token: String,
        stateDirectory: URL,
        vmID: String
    ) async throws -> JSONValue {
        let client = try await runtime.connectToGuestAgent(timeout: 5)
        let hello = try client.hello(token: token, helperVersion: VzDaemonKit.version)
        guard hello.capabilities.contains("guest_publish") else {
            client.close()
            throw RouteApplyError.invalid(
                "guest agent missing guest_publish capability; upgrade guest utils"
            )
        }
        let meta: [String: Any]
        do {
            meta = try client.upgradeServiceStream(
                name: params.name,
                method: params.method,
                path: params.path,
                headers: params.headers
            )
        } catch {
            client.close()
            throw error
        }

        let socket = try HelperSessionSocket(prefix: "s", vmID: vmID, stateDirectory: stateDirectory)
        DispatchQueue.global().async {
            defer { client.close() }
            guard let opener = socket.acceptOnce() else { return }
            forward(guest: client, to: opener, mux: params.mux)
            Darwin.close(opener)
        }
        var result: [String: JSONValue] = [
            "socket": .string(socket.path),
            "session_id": .string(socket.sessionID),
            "upgraded": .bool(true),
        ]
        // Raw HTTP bytes remain the default. Only clients that negotiate mux
        // can distinguish a clean exit from an interrupted stream.
        if params.mux { result["mux"] = .bool(true) }
        if let status = meta["status"] as? Int {
            result["status"] = .number(Double(status))
        }
        if let contentType = meta["content_type"] as? String {
            result["content_type"] = .string(contentType)
        }
        return .object(result)
    }

    /// Poll the opener alongside the guest so either side can end a quiet stream.
    static func forward(guest: GuestAgentClient, to opener: Int32, mux: Bool = false) {
        defer {
            Darwin.shutdown(opener, SHUT_RDWR)
            guest.interruptIO()
        }
        while let (type, payload) = try? guest.readMux(timeout: 3600, watchingOpener: opener) {
            if mux {
                guard let frame = try? GuestAgentMux.encode(type: type, payload: payload),
                      SocketIO.writeAll(frame, to: opener) else { return }
            } else if type == .stdout, !SocketIO.writeAll(payload, to: opener) {
                return
            }
            if type == .exit { return }
        }
    }
}
