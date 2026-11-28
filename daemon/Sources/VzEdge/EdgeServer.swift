import Darwin
import Foundation
import VzDaemonKit

enum EdgeServerError: Error, CustomStringConvertible {
    case system(String, Int32)
    case invalid(String)
    case conflict(String)

    var description: String {
        switch self {
        case let .system(operation, code):
            return "\(operation): \(String(cString: strerror(code)))"
        case let .invalid(message), let .conflict(message): return message
        }
    }
}

private struct EdgeManifest: Codable {
    let generation: Int64
    let digest: String
    let desired: JSONValue
}

final class EdgeServer: @unchecked Sendable {
    let socketPath: String
    private let stateDirectory: URL
    private let runtimeDirectory: URL
    private let manifestPath: URL
    private let lock = NSLock()
    private let reconcileLock = NSLock()
    private var rpcServer: UDSJSONRPCServer?
    private var stopped = false
    private var generation: Int64 = 0
    private var digest = ""
    private var desired: JSONValue = .object([:])
    private var lastError: String?
    private var ingressGuestWarning: String?
    private var ingressWatchdog: DispatchSourceTimer?
    private let ingressWatchdogLock = NSLock()
    private var cachedServiceSpecs: [EmbeddedProcessManager.Spec] = []
    private let dnsConfiguration: DNSConfiguration
    private let dnsServer: DNSServer
    private let portProxy = PortForwardProxy()
    private let gatewayProxy = HostGatewayIngressProxy()
    private let processes = EmbeddedProcessManager()
    private let hostNetworking: HostNetworkReconciler

    init(
        stateDirectory: URL,
        dnsConfiguration: DNSConfiguration = .environment(),
        hostNetworking: HostNetworkReconciler = HostNetworkReconciler()
    ) throws {
        self.stateDirectory = stateDirectory
        self.dnsConfiguration = dnsConfiguration
        self.hostNetworking = hostNetworking
        dnsServer = DNSServer(configuration: dnsConfiguration)
        runtimeDirectory = stateDirectory.appendingPathComponent("runtime/edge", isDirectory: true)
        manifestPath = runtimeDirectory.appendingPathComponent("manifest.json")
        socketPath = stateDirectory.appendingPathComponent("edge.sock").path
        try FileManager.default.createDirectory(
            at: runtimeDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = chmod(stateDirectory.path, 0o700)
        _ = chmod(runtimeDirectory.path, 0o700)
        restoreManifest()
    }

    func run() throws {
        SocketIO.raiseFileDescriptorLimit()
        let server = UDSJSONRPCServer(
            socketPath: socketPath,
            // Edge reconcile payloads (Caddyfiles, DNS records) can be large.
            options: .init(probeExistingSocket: false)
        ) { [weak self] line, _ in
            guard let self else { return .close }
            return .respond(self.response(for: line))
        }
        guard lock.withLock({ () -> Bool in
            guard !stopped else { return false }
            rpcServer = server
            return true
        }) else { return }
        do {
            try prepareSocketPath()
            do {
                try server.bindAndListen()
            } catch let UDSJSONRPCServerError.system(operation, code) {
                throw EdgeServerError.system(operation, code)
            }
            startIngressWatchdog()
            try server.serve()
        } catch {
            stop()
            throw error
        }
    }

    /// Idempotent; safe from signal handlers and `run()` concurrently.
    func stop() {
        let server = lock.withLock { () -> UDSJSONRPCServer?? in
            guard !stopped else { return .none }
            stopped = true
            let server = rpcServer
            rpcServer = nil
            return .some(server)
        }
        guard case let .some(rpc) = server else { return }
        ingressWatchdogLock.withLock {
            ingressWatchdog?.cancel()
            ingressWatchdog = nil
        }
        rpc?.stop()
        dnsServer.shutdown()
        portProxy.shutdown()
        gatewayProxy.shutdown()
        processes.shutdown()
    }

    private func response(for data: Data) -> JSONRPCResponse {
        let request: JSONRPCRequest
        do { request = try JSONRPCFraming.decode(JSONRPCRequest.self, from: data) }
        catch {
            return JSONRPCResponse(error: JSONRPCError(code: -32700, message: "Parse error"), id: .null)
        }
        let id = request.id ?? .null
        do {
            switch request.method {
            case "edge.health", "edge.status":
                return JSONRPCResponse(result: status(), id: id)
            case "dns.lookup":
                let params = try object(request.params)
                let name = try string("name", params)
                let network = try optionalString("network", params)
                let result = dnsServer.lookup(name, network: network)
                return JSONRPCResponse(result: .object([
                    "name": .string(DNSZoneBuilder.canonicalName(name)),
                    "network": network.map(JSONValue.string) ?? .null,
                    "host": result.host.map { .array($0.map(JSONValue.string)) } ?? .null,
                    "guest": result.guest.map { .array($0.map(JSONValue.string)) } ?? .null,
                ]), id: id)
            case "edge.reconcile":
                let params = try object(request.params)
                let nextGeneration = try int64("generation", params)
                let nextDigest = try string("digest", params)
                guard let nextDesired = params["desired"] else {
                    throw EdgeServerError.invalid("desired is required")
                }
                return JSONRPCResponse(
                    result: try reconcile(
                        generation: nextGeneration, digest: nextDigest, desired: nextDesired
                    ), id: id
                )
            default:
                return JSONRPCResponse(
                    error: JSONRPCError(code: -32601, message: "Method not found"), id: id
                )
            }
        } catch let error as EdgeServerError {
            let code = { if case .conflict = error { return -32042 }; return -32602 }()
            return JSONRPCResponse(error: JSONRPCError(code: code, message: error.description), id: id)
        } catch {
            lock.withLock { lastError = String(describing: error) }
            return JSONRPCResponse(
                error: JSONRPCError(code: -32043, message: String(describing: error)), id: id
            )
        }
    }

    func reconcile(generation next: Int64, digest nextDigest: String,
                   desired nextDesired: JSONValue) throws -> JSONValue {
        try reconcileLock.withLock {
            let current = lock.withLock { (generation, digest, desired) }
            if next < current.0 { throw EdgeServerError.conflict("stale edge generation \(next)") }
            if next == current.0 {
                guard nextDigest == current.1 else {
                    throw EdgeServerError.conflict("edge generation digest conflict")
                }
                return status()
            }
            guard !nextDigest.isEmpty else { throw EdgeServerError.invalid("digest is required") }
            do {
                try apply(nextDesired)
                try persist(EdgeManifest(generation: next, digest: nextDigest, desired: nextDesired))
                lock.withLock {
                    generation = next
                    digest = nextDigest
                    desired = nextDesired
                    lastError = nil
                    ingressGuestWarning = nil
                }
                return status()
            } catch {
                lock.withLock { lastError = String(describing: error) }
                if current.0 > 0 { try? apply(current.2) }
                throw error
            }
        }
    }

    private func apply(_ value: JSONValue) throws {
        let desired = try object(value)
        let snapshot = try Self.parseSnapshot(desired["network_snapshot"] ?? .object([:]))
        let hostServices = try parseIngressHostServices(desired["host_services"] ?? .array([]))
        let dnsRecords = try array(desired["dns_records"] ?? .array([])).map(parseDNSRecord)
        let ports = try array(desired["port_forwards"] ?? .array([])).map(parsePort)
        let ingress = try array(desired["ingress"] ?? .array([]))
        let oidc = try array(desired["oidc"] ?? .array([]))

        var serviceSpecs: [EmbeddedProcessManager.Spec] = []
        var caddyIntents: [CaddyIntent] = []
        var gatewayBindings: [HostGatewayIngressProxy.Binding] = []
        var loopbackGateways = Set<String>(["127.0.0.1"])
        var ingressHttpPort: UInt16 = 80
        var ingressHttpsPort: UInt16 = 443
        let activeNetworks = snapshot.networks.filter {
            $0.runtimeState == "active" && !$0.isDockerBackend
        }
        let targetAliasCIDRs = Set(activeNetworks.map(\.cidr))
        var targetFirewall = Dictionary(uniqueKeysWithValues: activeNetworks.map { network in
            (
                network.cidr,
                DnsBind.FirewallBinding(
                    cidr: network.cidr,
                    allowedSources: [network.cidr],
                    tcpPorts: [],
                    dnsPort: dnsConfiguration.guestPort,
                    dnsBackendPort: dnsConfiguration.guestBackendPort
                )
            )
        })
        for raw in ingress {
            let params = try object(raw)
            let project = try safeProject(string("project", params))
            let caddyfile = try string("caddyfile", params)
            let binary = try string("binary", params)
            try requireBinary(binary, basename: "caddy")
            let workDir = runtimeDirectory.appendingPathComponent("ingress/\(project)", isDirectory: true)
            let configPath = try EdgeServiceConfiguration.write(
                caddyfile, directory: workDir,
                prefix: "Caddyfile"
            )
            let backendHTTP = try port("backend_http_port", params, default: try port("http_port", params, default: 80))
            let http = try port("http_port", params, default: 80)
            let https = try port("https_port", params, default: 443)
            let backendHTTPS = try port("backend_https_port", params, default: https)
            caddyIntents.append(
                CaddyIntent(
                    project: project,
                    caddyfile: caddyfile,
                    binary: binary,
                    backendHTTP: backendHTTP,
                    backendHTTPS: backendHTTPS,
                    workDir: workDir,
                    configPath: configPath
                )
            )
            ingressHttpPort = http
            ingressHttpsPort = https
            for gateway in try strings(params["gateways"] ?? .array([])) {
                if gateway == "127.0.0.1" || gateway.hasPrefix("127.") {
                    loopbackGateways.insert(gateway)
                }
                gatewayBindings.append(.init(
                    gatewayIP: gateway, port: http,
                    backendHost: "127.0.0.1", backendPort: backendHTTP
                ))
                gatewayBindings.append(.init(
                    gatewayIP: gateway, port: https,
                    backendHost: "127.0.0.1", backendPort: backendHTTPS
                ))
                if let network = activeNetworks.first(where: {
                    IPv4CIDR.hostService(for: $0.cidr) == gateway
                }) {
                    mergeFirewallBinding(
                        cidr: network.cidr,
                        allowedSources: [network.cidr],
                        ports: [http, https],
                        into: &targetFirewall
                    )
                }
            }
            for rawBinding in try array(params["gateway_bindings"] ?? .array([])) {
                let binding = try object(rawBinding)
                let cidr = try string("cidr", binding)
                guard targetAliasCIDRs.contains(cidr) else {
                    throw EdgeServerError.invalid("ingress gateway binding requires active vmnet \(cidr)")
                }
                let sources = try strings(binding["allowed_sources"] ?? .array([.string(cidr)]))
                mergeFirewallBinding(
                    cidr: cidr,
                    allowedSources: sources,
                    ports: [http, https],
                    into: &targetFirewall
                )
            }
        }
        gatewayBindings = HostGatewayIngressProxy.uniqueBindings(gatewayBindings)
        serviceSpecs.append(
            contentsOf: try makeCaddySpecs(intents: caddyIntents)
        )
        for raw in oidc {
            let params = try object(raw)
            let project = try safeProject(string("project", params))
            let processName = try string("processName", params)
            let kind = processName.hasPrefix("oidc-simple-") ? "oidc-simple" : "dex"
            let binary = try string("binary", params)
            try requireBinary(binary, basename: kind == "dex" ? "dex" : "vzctl-oidc-simple")
            let configName = try optionalString("configName", params) ?? (kind == "dex" ? "config.yaml" : "config.json")
            let ext = (configName as NSString).pathExtension
            let workDir = runtimeDirectory.appendingPathComponent("oidc/\(project)", isDirectory: true)
            let configPath = try EdgeServiceConfiguration.write(
                try string("config", params), directory: workDir,
                prefix: "config", suffix: ext.isEmpty ? "" : ".\(ext)"
            )
            let templates = try strings(params["arguments"] ?? .array([.string("serve"), .string("{config}")]))
            let arguments = templates.map { $0.replacingOccurrences(of: "{config}", with: configPath) }
            let expectedArguments = kind == "dex" ? ["serve", configPath] : ["--config", configPath]
            guard arguments == expectedArguments else {
                throw EdgeServerError.invalid("unsupported \(kind) arguments")
            }
            let readiness = try loopbackEndpoint(string("listen", params))
            serviceSpecs.append(.init(
                kind: kind, project: project, name: processName,
                binary: binary, arguments: arguments,
                workDir: workDir.path,
                pidFile: workDir.appendingPathComponent("oidc.pid").path,
                env: [:], readiness: .init(host: readiness.0, port: readiness.1)
            ))
        }

        try hostNetworking.prepare(
            targetCIDRs: targetAliasCIDRs,
            targetFirewall: targetFirewall
        )
        _ = try processes.reconcile(serviceSpecs)
        lock.withLock { cachedServiceSpecs = serviceSpecs }
        _ = try portProxy.ensure(ports)
        let ingressResult = gatewayProxy.ensureWithProbe(
            gatewayBindings,
            loopbackGateways: loopbackGateways,
            httpPort: ingressHttpPort,
            httpsPort: ingressHttpsPort
        )
        if gatewayBindings.isEmpty {
            ingressGuestWarning = nil
        } else {
            ingressGuestWarning = try evaluateIngressGatewayEnsure(
                ingressResult,
                loopbackGateways: loopbackGateways,
                httpPort: ingressHttpPort,
                httpsPort: ingressHttpsPort
            )
        }
        dnsServer.setIngressHostServices(
            hosts: hostServices.hosts,
            guestAddresses: hostServices.guestAddresses
        )
        dnsServer.setRuntimeRecords(dnsRecords)
        let dns = dnsServer.reload(snapshot: snapshot)
        guard dns.ok else { throw EdgeServerError.invalid(dns.lastError ?? "DNS reconcile failed") }
        try hostNetworking.finish(
            targetCIDRs: targetAliasCIDRs,
            targetFirewall: targetFirewall
        )
    }

    func status() -> JSONValue {
        let state = lock.withLock { (generation, digest, lastError) }
        let dns = dnsServer.health()
        let services = processes.statusAll()
        let servicesOK = services.allSatisfy { $0["running"] == .bool(true) }
        let ingressWarning = lock.withLock { ingressGuestWarning }
        let loopbackOK = gatewayProxy.loopbackHealthy()
        let orphanCaddy = lock.withLock {
            cachedServiceSpecs
                .filter { $0.kind == "caddy" }
                .map { processes.orphanCount(for: $0) }
                .reduce(0, +)
        }
        return .object([
            "ok": .bool(dns.ok && servicesOK && state.2 == nil && loopbackOK),
            "version": .string(VzDaemonKit.version),
            "generation": .number(Double(state.0)),
            "digest": .string(state.1),
            "socket": .string(socketPath),
            "dns": dns.json,
            "port_forwards": .array(portProxy.list().map(\.json)),
            "ingress_bindings": .number(Double(gatewayProxy.list().count)),
            "ingress_loopback_ok": .bool(loopbackOK),
            "ingress_orphan_caddy": .number(Double(orphanCaddy)),
            "ingress_guest_warning": ingressWarning.map(JSONValue.string) ?? .null,
            "host_aliases": .number(Double(hostNetworking.aliasCount)),
            "services": .array(services.map(JSONValue.object)),
            "last_error": state.2.map(JSONValue.string) ?? .null,
        ])
    }

    private func restoreManifest() {
        guard FileManager.default.fileExists(atPath: manifestPath.path) else { return }
        do {
            let manifest = try JSONDecoder().decode(
                EdgeManifest.self, from: Data(contentsOf: manifestPath)
            )
            try apply(manifest.desired)
            lock.withLock {
                generation = manifest.generation
                digest = manifest.digest
                desired = manifest.desired
                lastError = nil
            }
        } catch {
            lock.withLock { lastError = "manifest recovery: \(error)" }
        }
    }

    private func persist(_ manifest: EdgeManifest) throws {
        let temporary = manifestPath.appendingPathExtension("tmp")
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: temporary, options: .atomic)
        _ = chmod(temporary.path, 0o600)
        if FileManager.default.fileExists(atPath: manifestPath.path) {
            try FileManager.default.removeItem(at: manifestPath)
        }
        try FileManager.default.moveItem(at: temporary, to: manifestPath)
    }

    /// One Caddy child when stacks share loopback ports; otherwise one child per project.
    private func makeCaddySpecs(
        intents: [CaddyIntent]
    ) throws -> [EmbeddedProcessManager.Spec] {
        try CaddyProcessPlan.children(from: intents).map { child in
            for workDir in child.reapWorkDirs {
                EmbeddedProcessReaper.reapStale(
                    binary: child.binary,
                    workDir: workDir.path,
                    pidFile: workDir.appendingPathComponent("caddy.pid").path
                )
            }
            let workDir: URL
            let configPath: String
            if child.shared {
                workDir = runtimeDirectory.appendingPathComponent("ingress", isDirectory: true)
                configPath = try EdgeServiceConfiguration.write(
                    child.caddyfile, directory: workDir,
                    prefix: "Caddyfile"
                )
            } else {
                workDir = child.workDir
                configPath = child.configPath
            }
            return .init(
                kind: "caddy",
                project: child.project,
                name: child.name,
                binary: child.binary,
                arguments: ["run", "--config", configPath, "--adapter", "caddyfile"],
                workDir: workDir.path,
                pidFile: workDir.appendingPathComponent("caddy.pid").path,
                env: [:],
                readiness: .init(host: "127.0.0.1", port: child.backendHTTP)
            )
        }
    }

    static func parseSnapshot(_ value: JSONValue) throws -> NetworkSnapshot {
        let values = try object(value)
        let networks = try array(values["networks"] ?? .array([])).map { raw -> NetworkRecord in
            let item = try object(raw)
            var record = NetworkRecord(
                name: try string("name", item), cidr: try string("cidr", item),
                mode: try optionalString("mode", item) ?? "shared",
                natEgress: bool("nat_egress", item, default: true),
                backend: try optionalString("backend", item) ?? NetworkRecord.backendVmnet,
                labels: try labels(item["labels"]), project: try optionalString("project", item),
                stack: try optionalString("stack", item),
                runtimeState: try optionalString("runtime_state", item) ?? "active",
                lastError: try optionalString("last_error", item),
                updatedAt: try optionalString("updated_at", item) ?? ""
            )
            record.id = try optionalString("id", item) ?? record.name
            return record
        }
        var ids: Set<String> = []
        var activeCIDRs: Set<String> = []
        for network in networks {
            guard !network.id.isEmpty, ids.insert(network.id).inserted else {
                throw EdgeServerError.invalid("duplicate or empty network id")
            }
            // PF and host aliases refer to physical CIDRs. Two active owners
            // cannot safely share that key, even when their IDs differ.
            if network.runtimeState == "active", !network.isDockerBackend,
               !activeCIDRs.insert(network.cidr).inserted {
                throw EdgeServerError.invalid("duplicate active vmnet CIDR \(network.cidr)")
            }
        }
        let attachments = try array(values["attachments"] ?? .array([])).map { raw -> NetworkAttachmentRecord in
            let item = try object(raw)
            var record = NetworkAttachmentRecord(
                vmID: try string("vm_id", item), networkName: try string("network", item),
                ip: try string("ip", item), labels: try labels(item["labels"]),
                project: try optionalString("project", item), stack: try optionalString("stack", item),
                updatedAt: try optionalString("updated_at", item) ?? ""
            )
            if let id = try optionalString("network_id", item) {
                record.networkID = id
            } else {
                // A legacy short name may also be another network's physical
                // ID. Missing identity is safe only when the name is unique.
                let candidates = networks.filter { $0.name == record.networkName }
                guard candidates.count == 1, let network = candidates.first else {
                    throw EdgeServerError.invalid(
                        "ambiguous or missing network_id for attachment network \(record.networkName)"
                    )
                }
                record.networkID = network.id
            }
            return record
        }
        return NetworkSnapshot(networks: networks, attachments: attachments)
    }

    private func parseDNSRecord(_ value: JSONValue) throws -> DNSRuntimeRecord {
        let item = try object(value)
        return DNSRuntimeRecord(
            name: try string("name", item),
            network: try string("network", item),
            listenerNetwork: try string("listener_network", item),
            stack: try string("stack", item),
            project: try string("project", item),
            ip: try string("ip", item)
        )
    }

    private func parsePort(_ raw: JSONValue) throws -> PortForwardRecord {
        let item = try object(raw)
        return PortForwardRecord(
            bind: try string("bind", item), hostPort: try port("host_port", item),
            guestIP: try string("guest_ip", item), guestPort: try port("guest_port", item),
            vmID: try string("vm_id", item), source: try string("source", item),
            project: try string("project", item), stack: try string("stack", item),
            state: try optionalString("state", item) ?? "active",
            updatedAt: try optionalString("updated_at", item) ?? ""
        )
    }

    private func prepareSocketPath() throws {
        if FileManager.default.fileExists(atPath: socketPath) {
            let probe = VzEdgeClient(socketPath: socketPath, timeoutSeconds: 1)
            if (try? probe.health()) != nil { throw EdgeServerError.conflict("vz-edge already running") }
            Darwin.unlink(socketPath)
        }
    }

    private func startIngressWatchdog() {
        ingressWatchdogLock.lock()
        defer { ingressWatchdogLock.unlock() }
        guard ingressWatchdog == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            _ = self?.gatewayProxy.repairLoopbackIfNeeded()
        }
        timer.resume()
        ingressWatchdog = timer
    }
}

private func object(_ value: JSONValue?) throws -> [String: JSONValue] {
    guard case let .object(values)? = value else { throw EdgeServerError.invalid("object required") }
    return values
}

private func array(_ value: JSONValue) throws -> [JSONValue] {
    guard case let .array(values) = value else { throw EdgeServerError.invalid("array required") }
    return values
}

private func string(_ key: String, _ values: [String: JSONValue]) throws -> String {
    guard case let .string(value)? = values[key], !value.isEmpty else {
        throw EdgeServerError.invalid("\(key) is required")
    }
    return value
}

private func optionalString(_ key: String, _ values: [String: JSONValue]) throws -> String? {
    guard let raw = values[key], raw != .null else { return nil }
    guard case let .string(value) = raw else { throw EdgeServerError.invalid("\(key) must be string") }
    return value
}

private func strings(_ value: JSONValue) throws -> [String] {
    try array(value).map {
        guard case let .string(item) = $0 else { throw EdgeServerError.invalid("string array required") }
        return item
    }
}

private struct IngressHostServiceEntry {
    let hosts: [String]
    let guestAddresses: [String: [String: String]]
}

private func parseIngressHostServices(_ value: JSONValue) throws -> IngressHostServiceEntry {
    var hosts: [String] = []
    var guestAddresses: [String: [String: String]] = [:]
    for item in try array(value) {
        switch item {
        case let .string(name):
            hosts.append(name)
        case let .object(fields):
            let host = try string("host", fields)
            hosts.append(host)
            if let guestField = fields["guest"] {
                let guestObject = try object(guestField)
                var perNetwork: [String: String] = [:]
                for (network, ipValue) in guestObject {
                    guard case let .string(ip) = ipValue, !ip.isEmpty else {
                        throw EdgeServerError.invalid("ingress guest address must be a non-empty string")
                    }
                    perNetwork[network] = ip
                }
                if !perNetwork.isEmpty {
                    guestAddresses[DNSZoneBuilder.canonicalName(host)] = perNetwork
                }
            }
        default:
            throw EdgeServerError.invalid("host_services entry must be string or object")
        }
    }
    return IngressHostServiceEntry(hosts: hosts, guestAddresses: guestAddresses)
}

private func mergeFirewallBinding(
    cidr: String,
    allowedSources: [String],
    ports: [UInt16],
    into bindings: inout [String: DnsBind.FirewallBinding]
) {
    let existing = bindings[cidr]
    bindings[cidr] = DnsBind.FirewallBinding(
        cidr: cidr,
        allowedSources: Array(Set((existing?.allowedSources ?? []) + allowedSources)).sorted(),
        tcpPorts: Array(Set((existing?.tcpPorts ?? []) + ports)).sorted(),
        dnsPort: existing?.dnsPort,
        dnsBackendPort: existing?.dnsBackendPort
    )
}

private func port(_ key: String, _ values: [String: JSONValue], default fallback: UInt16? = nil) throws -> UInt16 {
    guard let raw = values[key] else {
        if let fallback { return fallback }
        throw EdgeServerError.invalid("\(key) is required")
    }
    guard case let .number(number) = raw, number >= 1, number <= 65_535 else {
        throw EdgeServerError.invalid("invalid \(key)")
    }
    return UInt16(number)
}

private func int64(_ key: String, _ values: [String: JSONValue]) throws -> Int64 {
    guard case let .number(value)? = values[key], value >= 0 else {
        throw EdgeServerError.invalid("invalid \(key)")
    }
    return Int64(value)
}

private func bool(_ key: String, _ values: [String: JSONValue], default fallback: Bool) -> Bool {
    guard case let .bool(value)? = values[key] else { return fallback }
    return value
}

private func labels(_ value: JSONValue?) throws -> [String: String] {
    guard let value else { return [:] }
    let raw = try object(value)
    var result: [String: String] = [:]
    for (key, value) in raw {
        guard case let .string(item) = value else { throw EdgeServerError.invalid("label must be string") }
        result[key] = item
    }
    return result
}

private func safeProject(_ value: String) throws -> String {
    guard !value.isEmpty, value.utf8.count <= 63,
          value.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
        throw EdgeServerError.invalid("invalid project")
    }
    return value
}

private func requireBinary(_ path: String, basename: String) throws {
    guard URL(fileURLWithPath: path).lastPathComponent == basename else {
        throw EdgeServerError.invalid("edge service binary must be \(basename)")
    }
}

func evaluateIngressGatewayEnsure(
    _ result: HostGatewayIngressProxy.EnsureResult,
    loopbackGateways: Set<String>,
    httpPort: UInt16,
    httpsPort: UInt16
) throws -> String? {
    for gateway in loopbackGateways {
        for port in [httpPort, httpsPort] {
            let key = "\(gateway):\(port)"
            if let failure = result.skipped.first(where: { $0.0.key == key }) {
                throw EdgeServerError.invalid("ingress listener \(key): \(failure.1)")
            }
            guard result.active.contains(where: { $0.key == key }) else {
                throw EdgeServerError.invalid("ingress listener \(key): missing")
            }
        }
    }
    let guestSkips = result.skipped.filter { !loopbackGateways.contains($0.0.gatewayIP) }
    guard !guestSkips.isEmpty else { return nil }
    return guestSkips
        .map { "ingress listener \($0.0.gatewayIP):\($0.0.port): \($0.1)" }
        .joined(separator: "; ")
}

private func loopbackEndpoint(_ value: String) throws -> (String, UInt16) {
    guard let separator = value.lastIndex(of: ":"),
          String(value[..<separator]) == "127.0.0.1",
          let port = UInt16(value[value.index(after: separator)...]), port > 0 else {
        throw EdgeServerError.invalid("service listen must be 127.0.0.1:port")
    }
    return ("127.0.0.1", port)
}
