import Darwin
import Foundation
import VzDaemonKit

enum NetServerError: Error, CustomStringConvertible {
    case system(String, Int32)
    case socketInUse(String)
    case socketPathTooLong

    var description: String {
        switch self {
        case let .system(operation, code):
            return "\(operation): \(String(cString: strerror(code)))"
        case let .socketInUse(path):
            return "vz-net already listens at \(path)"
        case .socketPathTooLong:
            return "Unix socket path is too long"
        }
    }
}

final class NetServer: @unchecked Sendable {
    let socketPath: String
    private let store = NetRuntimeStore()
    private let stateLock = NSLock()
    private var rpcServer: UDSJSONRPCServer?
    private var stopped = false

    init(stateDirectory: URL) throws {
        try FileManager.default.createDirectory(
            at: stateDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard chmod(stateDirectory.path, 0o700) == 0 else {
            throw NetServerError.system("chmod state directory", errno)
        }
        socketPath = stateDirectory.appendingPathComponent("net.sock").path
    }

    func run() throws {
        SocketIO.raiseFileDescriptorLimit()
        // Root may inspect vz-net (diagnostics); other users are rejected.
        let server = UDSJSONRPCServer(
            socketPath: socketPath,
            options: .init(allowedPeerUIDs: [geteuid(), 0], maxLineBytes: 1_048_576)
        ) { [weak self] line, _ in
            guard let self else { return .close }
            return .respond(self.response(for: line))
        }
        guard stateLock.withLock({ () -> Bool in
            guard !stopped else { return false }
            rpcServer = server
            return true
        }) else { return }
        do {
            do {
                try server.bindAndListen()
            } catch UDSJSONRPCServerError.socketInUse(let path) {
                throw NetServerError.socketInUse(path)
            } catch UDSJSONRPCServerError.socketPathTooLong {
                throw NetServerError.socketPathTooLong
            } catch let UDSJSONRPCServerError.system(operation, code) {
                throw NetServerError.system(operation, code)
            }
            try server.serve()
        } catch {
            stop()
            throw error
        }
    }

    /// Graceful only; idempotent. Releases every vmnet ref before stopping the
    /// RPC server: `run()` returns once the server stops and the process exits
    /// right after, so a later release would race process exit and orphan the
    /// CIDRs in vmnet until host reboot.
    func stop() {
        let server = stateLock.withLock { () -> UDSJSONRPCServer?? in
            guard !stopped else { return .none }
            stopped = true
            let server = rpcServer
            rpcServer = nil
            return .some(server)
        }
        guard case let .some(rpc) = server else { return }
        store.shutdown()
        rpc?.stop()
    }

    private func response(for data: Data) -> JSONRPCResponse {
        let request: JSONRPCRequest
        do {
            request = try JSONRPCFraming.decode(JSONRPCRequest.self, from: data)
        } catch {
            return JSONRPCResponse(
                error: JSONRPCError(code: -32700, message: "Parse error"),
                id: .null
            )
        }
        guard request.jsonrpc == "2.0", !request.method.isEmpty else {
            return JSONRPCResponse(
                error: JSONRPCError(code: -32600, message: "Invalid Request"),
                id: request.id ?? .null
            )
        }
        return dispatch(request)
    }

    private func dispatch(_ request: JSONRPCRequest) -> JSONRPCResponse {
        let id = request.id ?? .null
        do {
            switch request.method {
            case "health":
                return JSONRPCResponse(
                    result: .object([
                        "ok": .bool(true),
                        "version": .string(VzDaemonKit.version),
                        "networks": .number(Double(store.networkCount())),
                    ]),
                    id: id
                )
            case "net.acquire":
                let params = try objectParams(request.params)
                guard case let .string(name)? = params["name"],
                      case let .string(cidr)? = params["cidr"]
                else {
                    throw NetRuntimeError.invalid("name and cidr are required")
                }
                let mode: String
                if case let .string(value)? = params["mode"] {
                    mode = value
                } else {
                    mode = "shared"
                }
                let natEgress: Bool
                if case let .bool(value)? = params["nat_egress"] {
                    natEgress = value
                } else {
                    natEgress = true
                }
                let info = try store.acquire(
                    name: name,
                    cidr: cidr,
                    mode: mode,
                    natEgress: natEgress
                )
                return JSONRPCResponse(result: info.json, id: id)
            case "net.release":
                let params = try objectParams(request.params)
                guard case let .string(name)? = params["name"] else {
                    throw NetRuntimeError.invalid("name is required")
                }
                let info = try store.release(name: name)
                return JSONRPCResponse(
                    result: .object([
                        "released": .bool(true),
                        "name": .string(info.name),
                    ]),
                    id: id
                )
            case "net.list":
                let networks = try store.list()
                return JSONRPCResponse(
                    result: .object([
                        "networks": .array(networks.map(\.json)),
                    ]),
                    id: id
                )
            case "net.serialize":
                let params = try objectParams(request.params)
                guard case let .string(name)? = params["name"] else {
                    throw NetRuntimeError.invalid("name is required")
                }
                let blob = try store.serialize(name: name)
                return JSONRPCResponse(
                    result: .object([
                        "name": .string(name),
                        "serialization": .string(VmnetSerialization.base64(from: blob)),
                    ]),
                    id: id
                )
            case "net.verify":
                return JSONRPCResponse(
                    result: .object(["networks": .array(try store.verify())]),
                    id: id
                )
            default:
                return JSONRPCResponse(
                    error: JSONRPCError(code: -32601, message: "Method not found"),
                    id: id
                )
            }
        } catch let error as NetRuntimeError {
            return JSONRPCResponse(
                error: JSONRPCError(code: error.rpcCode, message: error.description),
                id: id
            )
        } catch {
            return JSONRPCResponse(
                error: JSONRPCError(code: -32032, message: String(describing: error)),
                id: id
            )
        }
    }

    private func objectParams(_ params: JSONValue?) throws -> [String: JSONValue] {
        guard let params else { return [:] }
        guard case let .object(values) = params else {
            throw NetRuntimeError.invalid("params must be an object")
        }
        return values
    }
}
