import Darwin
import Foundation
import VzDaemonKit

enum HelperState: String, Sendable {
    case starting, running, stopped, failed
}

final class SupervisorReporter: @unchecked Sendable {
    private let vmID: String
    private let bundle: String
    private let socketPath: String
    private let graphics: Bool
    private let logLock = NSLock()
    private var lastError: String?

    init(vmID: String, bundle: String, socketPath: String, graphics: Bool = false) {
        self.vmID = vmID
        self.bundle = bundle
        self.socketPath = socketPath
        self.graphics = graphics
    }

    func report(
        _ state: HelperState,
        method: String = "helper.state",
        error: String? = nil
    ) {
        var params: [String: JSONValue] = [
            "vm_id": .string(vmID),
            "state": .string(state.rawValue),
            "pid": .number(Double(getpid())),
            "bundle": .string(bundle),
            "graphics": .bool(graphics),
        ]
        if let error { params["error"] = .string(error) }
        let request = JSONRPCRequest(
            method: method,
            params: .object(params),
            id: .number(Double.random(in: 1...9_000_000))
        )
        do {
            _ = try send(request)
            logLock.withLock { lastError = nil }
        } catch {
            let message = String(describing: error)
            let shouldLog = logLock.withLock { () -> Bool in
                defer { lastError = message }
                return lastError != message
            }
            if shouldLog {
                DaemonLog.error("helper \(vmID): supervisor unavailable; retrying: \(message)")
            }
        }
    }

    func reportClockCorrection(
        _ result: AgentTimeHintResult,
        reason: AgentTimeHintReason
    ) {
        let request = JSONRPCRequest(
            method: "vm.clock_corrected",
            params: .object([
                "vm_id": .string(vmID),
                "reason": .string(reason.rawValue),
                "observed_guest_unix_ms": .number(Double(result.observedGuestUnixMS)),
                "offset_ms": .number(Double(result.offsetMS)),
                "action": .string(result.action.rawValue),
            ]),
            id: .number(Double.random(in: 1...9_000_000))
        )
        do {
            _ = try send(request)
        } catch {
            DaemonLog.error("helper \(vmID): supervisor unavailable; clock correction report deferred")
        }
    }

    private func send(_ request: JSONRPCRequest) throws -> JSONRPCResponse {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HelperError.system("socket", errno) }
        defer { Darwin.close(fd) }

        guard let connected = SocketIO.withUnixAddress(path: socketPath, {
            Darwin.connect(fd, $0, $1)
        }) else {
            throw HelperError.invalid("supervisor socket path is too long")
        }
        guard connected == 0 else { throw HelperError.system("connect \(socketPath)", errno) }

        let encoded = try JSONRPCFraming.encode(request)
        let wrote = SocketIO.writeAll(encoded, to: fd)
        guard wrote else { throw HelperError.system("write supervisor request", errno) }

        var response = Data()
        var byte: UInt8 = 0
        while Darwin.read(fd, &byte, 1) == 1 {
            response.append(byte)
            if byte == 0x0A { break }
        }
        guard response.last == 0x0A else {
            throw HelperError.invalid("supervisor closed without response")
        }
        return try JSONRPCFraming.decode(JSONRPCResponse.self, from: response)
    }
}
