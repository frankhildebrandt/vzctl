import Darwin
import Foundation
import VzDaemonKit

enum SupervisorError: Error, CustomStringConvertible {
    case system(String, Int32)
    case socketInUse(String)
    case socketPathTooLong
    case database(String)
    /// SQLite constraint violation (UNIQUE / FK / CHECK) — a genuine conflict.
    case databaseConstraint(String)

    var description: String {
        switch self {
        case let .system(operation, code):
            return "\(operation): \(String(cString: strerror(code)))"
        case let .socketInUse(path):
            return "supervisor already listens at \(path)"
        case .socketPathTooLong:
            return "Unix socket path is too long"
        case let .database(message), let .databaseConstraint(message):
            return "SQLite: \(message)"
        }
    }
}

final class SupervisorServer: @unchecked Sendable {
    static let proxiedAgentMethods: Set<String> = [
        "vm.agent.health",
        "vm.agent.version",
        "vm.agent.report_ip",
        "vm.agent.ca_inject",
        "vm.agent.network_probe",
        "vm.agent.stats",
        "vm.agent.services.list",
        "vm.agent.services.http",
        "vm.agent.services.stream",
        "vm.agent.systemd.status",
        "vm.agent.systemd.list",
        "vm.agent.systemd.show",
        "vm.agent.systemd.control",
        "vm.agent.systemd.events",
    ]

    let socketPath: String
    let databasePath: String

    let stateDirectory: URL
    private let startedAt = ContinuousClock.now
    let stateLock = NSLock()
    let edgeReconcileLock = NSLock()
    private var rpcServer: UDSJSONRPCServer?
    private var stopRequested = false
    let database: StateDatabase
    let networkRegistry: NetworkRegistry
    let edgeClient: VzEdgeClient
    var helpers: [String: HelperRecord] = [:]
    var helperProcesses: [String: Process] = [:]
    var helperStartupTimeout: TimeInterval = 5
    var expectedHelperStops: Set<String> = []
    /// Event fan-out to `events.subscribe` clients and SSE listeners (F74).
    let events = EventFanout()
    private var restServer: RestServer?
    var networkResilience: NetworkResilienceController?
    private var systemdEvents: SystemdEventBridge?
    private(set) var controllerReconciler: ControllerReconciler!
    private(set) var defaultDocker: DefaultDockerController!
    private let defaultDockerService: DefaultDockerService
    private(set) var sourceWatcher: SourceWatcher!
    private var storageMonitor: StorageMonitor!
    var lastIngressWatchdogReconcile = Date.distantPast
    private let restJobs: RestJobRunner
    let restRouter: RestRouter
    private let apiListenSpec: RestListenSpec

    init(stateDirectory: URL, apiListen: RestListenSpec? = nil) throws {
        self.stateDirectory = stateDirectory
        try FileManager.default.createDirectory(
            at: stateDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard chmod(stateDirectory.path, 0o700) == 0 else {
            throw SupervisorError.system("chmod state directory", errno)
        }
        socketPath = stateDirectory.appendingPathComponent("vz.sock").path
        databasePath = stateDirectory.appendingPathComponent("state.sqlite").path
        database = try StateDatabase(path: databasePath)
        networkRegistry = try NetworkRegistry(database: database, stateDirectory: stateDirectory)
        edgeClient = VzEdgeClient(
            socketPath: VzEdgeClient.defaultSocketPath(stateDirectory: stateDirectory),
            timeoutSeconds: 90
        )
        apiListenSpec = try apiListen ?? RestConfig.resolve(
            stateDirectory: stateDirectory,
            flagValue: nil
        )
        restJobs = RestJobRunner(stateDirectory: stateDirectory)
        defaultDockerService = DefaultDockerService(stateDirectory: stateDirectory)
        restRouter = RestRouter(
            jobs: restJobs,
            database: database,
            stateDirectory: stateDirectory
        )
        controllerReconciler = ControllerReconciler(stateDirectory: stateDirectory) { [weak self] type, data in self?.emit(type: type, data: data) }
        defaultDocker = DefaultDockerController(stateDirectory: stateDirectory) { [weak self] type, data in self?.emit(type: type, data: data) }
        sourceWatcher = SourceWatcher(
            backend: .live(database: database, jobs: restJobs, stateDirectory: stateDirectory)
        ) { [weak self] type, data in self?.emit(type: type, data: data) }
        restRouter.sourceWatcher = sourceWatcher
        storageMonitor = StorageMonitor(
            worker: StorageMonitor.cliWorker(stateDirectory: stateDirectory),
            isRunning: { [weak self] in self?.isActive(vmID: $0) ?? false },
            event: { [weak self] type, data in self?.emit(type: type, data: data) },
            disksLost: { [weak self] in self?.endVMs(withLostDisks: $0) },
            awaitAnswer: { VolumeAccess.awaitAnswer(for: stateDirectory.appendingPathComponent("volumes/\($0)").path) }
        )
    }

    func run() throws {
        SocketIO.raiseFileDescriptorLimit()
        let server = UDSJSONRPCServer(
            socketPath: socketPath,
            options: .init(sendTimeout: 30, listenBacklog: 64)
        ) { [unowned self] line, connection in
            self.handleLine(line, connection: connection)
        }
        guard stateLock.withLock({ () -> Bool in
            guard !stopRequested else { return false }
            rpcServer = server
            return true
        }) else { return }
        do {
            do {
                try server.bindAndListen()
            } catch UDSJSONRPCServerError.socketInUse(let path) {
                throw SupervisorError.socketInUse(path)
            } catch UDSJSONRPCServerError.socketPathTooLong {
                throw SupervisorError.socketPathTooLong
            } catch let UDSJSONRPCServerError.system(operation, code) {
                throw SupervisorError.system(operation, code)
            }
            reconcileEdge(reason: "startup")

            restRouter.server = self
            let rest = try RestServer(listenSpec: apiListenSpec, router: restRouter, stateDirectory: stateDirectory)
            try rest.start()
            let resilience = NetworkResilienceController(
                probe: { [unowned self] in self.probeNetworkRecovery() },
                fallback: { [unowned self] result in self.attemptNetworkFallback(result) },
                event: { [unowned self] type, data in self.emit(type: type, data: data) }
            )
            let systemdBridge = SystemdEventBridge(
                stateDirectory: stateDirectory,
                runningVMs: { [unowned self] in
                    self.stateLock.withLock {
                        self.helpers.values
                            .filter { $0.state == "running" }
                            .map(\.vmID)
                    }
                },
                hasSubscriber: { [unowned self] in
                    self.events.hasSubscriber(matching: "vm.systemd.unit")
                },
                emit: { [unowned self] type, data in self.emit(type: type, data: data) }
            )
            // A signal may have raced with startup: publish components under the
            // lock so `stop()` either sees and stops them or startup bails out.
            let proceed = stateLock.withLock { () -> Bool in
                guard !stopRequested else { return false }
                restServer = rest
                networkResilience = resilience
                systemdEvents = systemdBridge
                return true
            }
            guard proceed else {
                rest.stop()
                throw CancellationError()
            }
            resilience.start()
            systemdBridge.start()
            controllerReconciler.start()
            defaultDocker.start()
            defaultDockerService.start()
            sourceWatcher.start()
            storageMonitor.start()

            try server.serve()
        } catch is CancellationError {
            stop()
            return
        } catch {
            stop()
            throw error
        }
        stop()
    }

    /// Idempotent and safe to call concurrently (signal handlers + `run()` exit).
    func stop() {
        let components = stateLock.withLock { () -> (
            UDSJSONRPCServer?, RestServer?, NetworkResilienceController?, SystemdEventBridge?
        )? in
            guard !stopRequested else { return nil }
            stopRequested = true
            let components = (rpcServer, restServer, networkResilience, systemdEvents)
            rpcServer = nil
            restServer = nil
            networkResilience = nil
            systemdEvents = nil
            return components
        }
        guard let (rpc, rest, resilience, systemd) = components else { return }
        controllerReconciler.stop()
        defaultDocker.stop()
        defaultDockerService.stop()
        sourceWatcher.stop()
        storageMonitor.stop()
        resilience?.stop()
        systemd?.stop()
        rpc?.stop()
        events.closeAll()
        rest?.stop()
        restJobs.shutdown()
        networkRegistry.shutdown()
    }

    /// In-process JSON-RPC dispatch for the REST control plane.
    func dispatchRPC(method: String, params: JSONValue? = nil) -> JSONRPCResponse {
        let request = JSONRPCRequest(method: method, params: params, id: .number(1))
        guard let data = try? JSONEncoder().encode(request) else {
            return JSONRPCResponse(
                error: JSONRPCError(code: -32700, message: "Encode error"),
                id: .null
            )
        }
        return response(for: data)
    }

    var apiListenDescription: String { apiListenSpec.description }

    static func helperTerminationMessage(
        status: Int32,
        reason: Process.TerminationReason
    ) -> String {
        switch reason {
        case .exit:
            return "helper exited with status \(status) before reporting an error"
        case .uncaughtSignal:
            return "helper terminated by signal \(status) before reporting an error"
        @unknown default:
            return "helper terminated unexpectedly with status \(status)"
        }
    }

    static func helperTerminationState(expected: Bool, status: Int32) -> String {
        expected || status == 0 ? "stopped" : "failed"
    }

    private func handleLine(
        _ line: Data,
        connection: UDSJSONRPCServer.Connection
    ) -> UDSJSONRPCServer.Reply {
        if let request = try? JSONRPCFraming.decode(JSONRPCRequest.self, from: line),
           request.method == "events.subscribe"
        {
            subscribe(connection, request: request)
            return .close
        }
        return .respond(response(for: line))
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
        guard request.jsonrpc == "2.0" else {
            return JSONRPCResponse(
                error: JSONRPCError(code: -32600, message: "Invalid Request"),
                id: request.id ?? .null
            )
        }

        return handleHealthRPC(request)
            ?? handleVMRPC(request)
            ?? handleNetworkRPC(request)
            ?? handleEdgeRPC(request)
            ?? handleApplyRPC(request)
            ?? handleControllerRPC(request)
            ?? JSONRPCResponse(
                error: JSONRPCError(code: -32601, message: "Method not found"),
                id: request.id ?? .null
            )
    }

    func handleHealthRPC(_ request: JSONRPCRequest) -> JSONRPCResponse? {
        switch request.method {
        case "daemon.health":
            let uptime = startedAt.duration(to: .now)
            let uptimeMilliseconds = uptime.components.seconds * 1_000
                + Int64(uptime.components.attoseconds / 1_000_000_000_000_000)
            let networkSnapshot = try? networkRegistry.snapshot()
            let orphanedNetworks = networkSnapshot?.networks.filter {
                $0.runtimeState != "active"
            }.count ?? 0
            let edgeHealth = vzEdgeHealth()
            let netHealth = vzNetHealth()
            // CP `ok` tracks local health; vz-net is reported separately so doctor
            // can WARN without treating the control plane as down.
            return JSONRPCResponse(
                result: .object([
                    "ok": .bool(true),
                    "version": .string(VzDaemonKit.version),
                    "pid": .number(Double(getpid())),
                    "uptime_ms": .number(Double(uptimeMilliseconds)),
                    "db_ok": .bool(true),
                    "networks": .number(Double(networkSnapshot?.networks.count ?? 0)),
                    "network_orphans": .number(Double(orphanedNetworks)),
                    "dns_ok": .bool(edgeHealth.ok),
                    "dns": edgeHealth.dns,
                    "vz_edge_ok": .bool(edgeHealth.ok),
                    "vz_edge": edgeHealth.json,
                    "vz_net_ok": .bool(netHealth.ok),
                    "vz_net": netHealth.json,
                    "network_resilience": stateLock.withLock({ networkResilience })?.health() ?? .object([
                        "state": .string("stopped"),
                    ]),
                ]),
                id: request.id ?? .null
            )
        case "daemon.version":
            return JSONRPCResponse(result: .string(VzDaemonKit.version), id: request.id ?? .null)
        default: return nil
        }
    }
}
