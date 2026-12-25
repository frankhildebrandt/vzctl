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
            forward(guest: client, to: opener)
            Darwin.close(opener)
        }
        var result: [String: JSONValue] = [
            "socket": .string(socket.path),
            "session_id": .string(socket.sessionID),
            "upgraded": .bool(true),
        ]
        if let status = meta["status"] as? Int {
            result["status"] = .number(Double(status))
        }
        if let contentType = meta["content_type"] as? String {
            result["content_type"] = .string(contentType)
        }
        return .object(result)
    }

    /// Copies guest output until the stream ends or the opener hangs up. The
    /// hangup is watched separately because a quiet guest never causes a write.
    static func forward(guest: GuestAgentClient, to opener: Int32) {
        let hangup = DispatchGroup()
        DispatchQueue.global().async(group: hangup) {
            var byte: UInt8 = 0
            var count: Int
            repeat { count = Darwin.read(opener, &byte, 1) } while count > 0 || (count < 0 && errno == EINTR)
            guest.interruptIO()
        }
        defer {
            Darwin.shutdown(opener, SHUT_RDWR)
            hangup.wait()
        }
        while let (type, payload) = try? guest.readMux(timeout: 3600), type != .exit {
            if type == .stdout, !SocketIO.writeAll(payload, to: opener) { return }
        }
    }
}
