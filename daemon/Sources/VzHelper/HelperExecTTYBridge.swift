import Darwin
import Foundation
import VzDaemonKit

enum HelperExecTTYBridge {
    static func start(
        params: HelperAgentRequest.ExecTTYParams,
        runtime: VirtualMachineRuntime,
        token: String,
        stateDirectory: URL,
        vmID: String
    ) async throws -> JSONValue {
        let client = try await runtime.connectToGuestAgent(timeout: 5)
        let hello = try client.hello(token: token, helperVersion: VzDaemonKit.version)
        guard hello.capabilities.contains("exec_tty") else {
            client.close()
            throw RouteApplyError.invalid(
                "guest agent missing exec_tty capability; rebake the base image"
            )
        }
        do {
            try client.upgradeTTYExec(
                argv: params.cmd,
                cwd: params.cwd,
                environment: params.env,
                cols: params.cols,
                rows: params.rows
            )
        } catch {
            client.close()
            throw error
        }

        let socket = try HelperSessionSocket(prefix: "e", vmID: vmID, stateDirectory: stateDirectory)
        DispatchQueue.global().async {
            defer { client.close() }
            guard let opener = socket.acceptOnce() else { return }
            forward(clientFD: opener, guest: client)
            Darwin.close(opener)
        }
        return .object([
            "socket": .string(socket.path),
            "session_id": .string(socket.sessionID),
        ])
    }

    static func forward(clientFD: Int32, guest: GuestAgentClient) {
        let input = DispatchGroup()
        DispatchQueue.global().async(group: input) {
            // A protocol stdin_eof still permits the client to read the exit
            // status. Only a transport disconnect tears down the guest PTY.
            defer { guest.interruptIO() }
            do {
                var ended = false
                while true {
                    let (type, payload) = try readMux(from: clientFD)
                    if !ended { try guest.writeMux(type: type, payload: payload) }
                    if type == .stdinEOF { ended = true }
                }
            } catch { return }
        }
        defer {
            // Wake both blocked directions before their owners close the FDs.
            Darwin.shutdown(clientFD, SHUT_RDWR)
            guest.interruptIO()
            input.wait()
        }
        do {
            while true {
                let (type, payload) = try guest.readMux(timeout: 3600)
                let frame = try GuestAgentMux.encode(type: type, payload: payload)
                if !SocketIO.writeAll(frame, to: clientFD) || type == .exit { return }
            }
        } catch { return }
    }

    private static func readMux(from fd: Int32) throws -> (GuestAgentMuxType, Data) {
        let header = try readExact(5, from: fd)
        let typeRaw = header[header.startIndex]
        guard let type = GuestAgentMuxType(rawValue: typeRaw) else {
            throw GuestAgentError.protocolViolation("unknown mux frame type")
        }
        let length = header.subdata(in: 1..<5).withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
        }
        guard length <= GuestAgentMux.maxFrame else {
            throw GuestAgentError.protocolViolation("mux frame exceeds 1 MiB")
        }
        let payload = length == 0 ? Data() : try readExact(Int(length), from: fd)
        return (type, payload)
    }

    private static func readExact(_ count: Int, from fd: Int32) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let received = data.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: offset), count - offset)
            }
            if received > 0 {
                offset += received
            } else if received == 0 {
                throw GuestAgentError.unavailable("cli socket closed")
            } else if errno == EINTR {
                continue
            } else {
                throw GuestAgentError.unavailable("cli socket read failed")
            }
        }
        return data
    }
}
