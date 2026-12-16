import Darwin
import Dispatch
import Foundation
import VzDaemonKit

final class HelperControlServer: @unchecked Sendable {
    let socketPath: String
    private let routeHandler: @Sendable (RouterOperation, RouterPlan) async throws -> JSONValue
    private let agentHandler: @Sendable (String, JSONValue?) async throws -> JSONValue
    private let mountHandler: @Sendable (String, JSONValue?) async throws -> JSONValue
    private let displayHandler: @Sendable () async throws -> JSONValue
    private let lock = NSLock()
    private var server: UDSJSONRPCServer?
    /// Route/mount mutations stay serialized like the former serial accept loop;
    /// agent calls run concurrently so a long `agent.exec` no longer blocks health.
    private let mutationLock = NSLock()
    /// Upper bound for one control request; the client hanging up cancels earlier.
    static let maxRequestDuration: TimeInterval = 3_600

    init(
        vmID: String,
        stateDirectory: URL,
        routeHandler: @escaping @Sendable (RouterOperation, RouterPlan) async throws -> JSONValue,
        agentHandler: @escaping @Sendable (String, JSONValue?) async throws -> JSONValue,
        mountHandler: @escaping @Sendable (String, JSONValue?) async throws -> JSONValue,
        displayHandler: @escaping @Sendable () async throws -> JSONValue
    ) {
        socketPath = stateDirectory
            .appendingPathComponent("helpers", isDirectory: true)
            .appendingPathComponent("\(StateFileName.socketComponent(vmID)).sock")
            .path
        self.routeHandler = routeHandler
        self.agentHandler = agentHandler
        self.mountHandler = mountHandler
        self.displayHandler = displayHandler
    }

    func start() throws {
        let server = UDSJSONRPCServer(
            socketPath: socketPath,
            options: .init(
                maxLineBytes: 1_048_576,
                readTimeout: 30,
                maxConnections: 64,
                singleRequest: true,
                listenBacklog: 16,
                probeExistingSocket: false
            )
        ) { [weak self] line, connection in
            guard let self else { return .close }
            return .respond(self.response(for: line, connection: connection))
        }
        do {
            try server.start()
        } catch let UDSJSONRPCServerError.system(operation, code) {
            throw HelperError.system(operation, code)
        } catch UDSJSONRPCServerError.socketPathTooLong {
            throw HelperError.invalid("helper control socket path is too long")
        }
        lock.withLock { self.server = server }
    }

    func stop() {
        let server = lock.withLock { () -> UDSJSONRPCServer? in
            let server = self.server
            self.server = nil
            return server
        }
        server?.stop()
    }

    deinit {
        stop()
    }

    private func response(for data: Data, connection: UDSJSONRPCServer.Connection) -> JSONRPCResponse {
        let request: JSONRPCRequest
        do {
            request = try JSONRPCFraming.decode(JSONRPCRequest.self, from: data)
        } catch {
            return JSONRPCResponse(
                error: JSONRPCError(code: -32602, message: String(describing: error)),
                id: .null
            )
        }
        let id = request.id ?? .null
        let notFound = JSONRPCResponse(
            error: JSONRPCError(code: -32601, message: "Method not found"), id: id
        )
        let work: @Sendable () async throws -> JSONValue
        let serialized: Bool
        if request.method == "display.open" {
            work = displayHandler
            serialized = false
        } else if request.method.hasPrefix("route.") {
            guard let operation = RouterOperation(
                rawValue: String(request.method.dropFirst("route.".count))
            ) else { return notFound }
            let plan: RouterPlan
            do {
                plan = try Self.plan(from: request.params)
            } catch {
                return JSONRPCResponse(
                    error: JSONRPCError(code: -32602, message: String(describing: error)),
                    id: .null
                )
            }
            let handler = routeHandler
            work = { try await handler(operation, plan) }
            serialized = operation != .status && operation != .plan
        } else if request.method.hasPrefix("agent.") {
            guard HelperAgentProxy.methods.contains(request.method) else { return notFound }
            let handler = agentHandler
            let method = request.method
            let params = request.params
            work = { try await handler(method, params) }
            serialized = false
        } else if request.method.hasPrefix("mount.") {
            guard ["mount.list", "mount.add", "mount.remove"].contains(request.method) else {
                return notFound
            }
            let handler = mountHandler
            let method = request.method
            let params = request.params
            work = { try await handler(method, params) }
            serialized = method != "mount.list"
        } else {
            return notFound
        }

        if serialized { mutationLock.lock() }
        defer { if serialized { mutationLock.unlock() } }
        let box = AsyncResultBox()
        let task = Task {
            do {
                box.finish(.success(try await work()))
            } catch {
                box.finish(.failure(error))
            }
        }
        // Blocks this dispatch worker (never a cooperative-pool thread) while
        // watching for client hangup, so abandoned requests get cancelled.
        guard let result = box.wait(
            timeout: Self.maxRequestDuration,
            abandoned: { SocketIO.peerClosed(connection.fd) }
        ) else {
            task.cancel()
            return JSONRPCResponse(
                error: JSONRPCError(code: -32019, message: "helper request cancelled or timed out"),
                id: id
            )
        }
        switch result {
        case let .success(value):
            return JSONRPCResponse(result: value, id: id)
        case let .failure(error):
            return JSONRPCResponse(error: Self.rpcError(from: error), id: id)
        }
    }

    private static func rpcError(from error: Error) -> JSONRPCError {
        if let routeError = error as? RouteApplyError {
            return JSONRPCError(code: routeError.rpcCode, message: routeError.description)
        }
        if let guestError = error as? GuestAgentError {
            return JSONRPCError(code: -32019, message: guestError.description)
        }
        if let helperError = error as? HelperError, case let .invalid(message) = helperError {
            return JSONRPCError(code: -32602, message: message)
        }
        return JSONRPCError(code: -32019, message: String(describing: error))
    }

    private static func plan(from value: JSONValue?) throws -> RouterPlan {
        guard case let .object(params)? = value,
              case let .string(vmID)? = params["vm_id"],
              case let .array(rawNetworks)? = params["networks"]
        else {
            throw RouteApplyError.invalid("invalid route plan")
        }
        let networks = try rawNetworks.map { item -> RouterNetwork in
            guard case let .object(values) = item,
                  case let .string(name)? = values["name"],
                  case let .string(cidr)? = values["cidr"],
                  case let .string(address)? = values["address"]
            else {
                throw RouteApplyError.invalid("invalid router network")
            }
            return RouterNetwork(name: name, cidr: cidr, address: address)
        }
        let rawPolicies: [JSONValue]
        if case let .array(items)? = params["policies"] {
            rawPolicies = items
        } else {
            rawPolicies = []
        }
        let policies = try rawPolicies.map { item -> ForwardPolicy in
            guard case let .object(values) = item,
                  case let .string(name)? = values["name"],
                  case let .string(network)? = values["network"],
                  case let .string(forward)? = values["forward"]
            else {
                throw RouteApplyError.invalid("invalid forward policy")
            }
            let rawAllows: [JSONValue]
            if case let .array(items)? = values["allow"] {
                rawAllows = items
            } else {
                rawAllows = []
            }
            let allows = try rawAllows.map { raw -> PolicyAllow in
                guard case let .object(allow) = raw,
                      case let .string(to)? = allow["to"],
                      case let .string(proto)? = allow["proto"]
                else {
                    throw RouteApplyError.invalid("invalid allow rule in policy \(name)")
                }
                let ports: [Int]
                if case let .array(values)? = allow["ports"] {
                    ports = try values.map {
                        guard case let .number(value) = $0, value.rounded() == value else {
                            throw RouteApplyError.invalid("invalid port in policy \(name)")
                        }
                        return Int(value)
                    }
                } else {
                    ports = []
                }
                return PolicyAllow(to: to, proto: proto, ports: ports)
            }
            return ForwardPolicy(
                name: name,
                network: network,
                forward: forward,
                allow: allows,
                via: {
                    if case let .string(via)? = values["via"] { return via }
                    return nil
                }()
            )
        }
        return try RouterPlan(vmID: vmID, networks: networks, policies: policies)
    }
}

final class AsyncResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var result: Result<JSONValue, Error>?

    func finish(_ value: Result<JSONValue, Error>) {
        let first = lock.withLock { () -> Bool in
            guard result == nil else { return false }
            result = value
            return true
        }
        if first { semaphore.signal() }
    }

    /// Waits on a dispatch thread; nil on timeout or when `abandoned()` turns true.
    func wait(
        timeout: TimeInterval,
        pollInterval: TimeInterval = 1,
        abandoned: () -> Bool = { false }
    ) -> Result<JSONValue, Error>? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            if semaphore.wait(timeout: .now() + min(pollInterval, remaining)) == .success {
                return lock.withLock { result }
            }
            if abandoned() { return nil }
        }
    }
}

enum RouterGuestConfigurator {
    static func run(
        _ operation: RouterOperation,
        _ plan: RouterPlan,
        runtime: VirtualMachineRuntime,
        token: String
    ) async throws -> JSONValue {
        let client = try await runtime.connectToGuestAgent(timeout: 5)
        defer { client.close() }
        _ = try client.hello(token: token, helperVersion: VzDaemonKit.version)
        let current = try currentConfiguration(client: client)
        let changes = policyChanges(current: current, desired: plan.json)
        if operation == .status {
            guard let current else {
                throw RouteApplyError.guest("router has no active vzctl nftables rules")
            }
            return response(
                configuration: current,
                changed: false,
                active: true,
                policyChanges: []
            )
        }
        if operation == .plan {
            return response(
                configuration: plan.json,
                changed: current != plan.json,
                active: current != nil,
                policyChanges: changes
            )
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(plan.json)
        let applied = try client.exec(
            argv: [
                "/usr/bin/sudo", "-n", "/usr/local/lib/vzctl/router-apply", plan.nftables,
            ],
            stdin: payload,
            timeoutMilliseconds: 30_000
        )
        guard applied.exit == 0, !applied.truncated else {
            let detail = applied.stderr.isEmpty ? applied.stdout : applied.stderr
            throw RouteApplyError.guest(
                "router apply failed (exit \(applied.exit)): \(detail)"
            )
        }
        return response(
            configuration: plan.json,
            changed: applied.stdout.contains("changed=true"),
            active: true,
            policyChanges: changes
        )
    }

    private static func currentConfiguration(client: GuestAgentClient) throws -> JSONValue? {
        let result = try client.exec(
            argv: ["/usr/bin/sudo", "-n", "/bin/sh", "-ceu", routerStatusScript],
            timeoutMilliseconds: 5_000
        )
        if result.exit == 3 { return nil }
        guard result.exit == 0, !result.truncated,
              let data = result.stdout.data(using: .utf8)
        else {
            throw RouteApplyError.guest(
                "router status failed (exit \(result.exit)): \(result.stderr)"
            )
        }
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    private static func response(
        configuration: JSONValue,
        changed: Bool,
        active: Bool,
        policyChanges: [JSONValue]
    ) -> JSONValue {
        guard case let .object(values) = configuration else { return .null }
        return .object([
            "changed": .bool(changed),
            "active": .bool(active),
            "forward_policy": values["forward_policy"] ?? .string("drop"),
            "policies": values["policies"] ?? .array([]),
            "rules": values["rules"] ?? .array([]),
            "policy_changes": .array(policyChanges),
        ])
    }

    private static func policyChanges(
        current: JSONValue?,
        desired: JSONValue
    ) -> [JSONValue] {
        func policies(_ value: JSONValue?) -> [String: JSONValue] {
            guard case let .object(root)? = value,
                  case let .array(items)? = root["policies"]
            else { return [:] }
            var result: [String: JSONValue] = [:]
            for item in items {
                guard case let .object(values) = item,
                      case let .string(name)? = values["name"]
                else { continue }
                result[name] = item
            }
            return result
        }
        let old = policies(current)
        let new = policies(desired)
        return Set(old.keys).union(new.keys).sorted().compactMap { name in
            let operation: String
            if old[name] == nil {
                operation = "add"
            } else if new[name] == nil {
                operation = "remove"
            } else if old[name] != new[name] {
                operation = "update"
            } else {
                return nil
            }
            return .object([
                "operation": .string(operation),
                "policy": .string(name),
            ])
        }
    }

    static let routerStatusScript = """
        if ! command -v nft >/dev/null 2>&1 ||
           ! nft list table inet vzctl >/dev/null 2>&1 ||
           [ ! -f /etc/vzctl/routes.json ]; then
          exit 3
        fi
        cat /etc/vzctl/routes.json
        """
}
