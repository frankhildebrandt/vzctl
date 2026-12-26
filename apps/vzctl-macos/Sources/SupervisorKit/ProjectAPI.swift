import CryptoKit
import Foundation

public struct SupervisorProject: Decodable, Hashable, Identifiable, Sendable {
    public let id: String
    public let path: String
    public let name: String
    public let openedAt: String?

    public init(id: String, path: String, name: String, openedAt: String? = nil) {
        self.id = id
        self.path = path
        self.name = name
        self.openedAt = openedAt
    }

    // A changed MRU timestamp must not invalidate an open project's navigation or tasks.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.path == rhs.path && lhs.name == rhs.name
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(path)
        hasher.combine(name)
    }
}

public struct ProjectVM: Decodable, Hashable, Identifiable, Sendable {
    public let id: String
    public let state: String
    public let name: String
    public let present: Bool
    public let graphics: Bool
    /// Unknown for a declared VM without a bundle and for older supervisors.
    public let storage: StoragePlace?

    public init(id: String, state: String, name: String? = nil, present: Bool = true, graphics: Bool = false,
                storage: StoragePlace? = nil) {
        self.id = id
        self.state = state
        self.name = name ?? id.split(separator: "/").last.map(String.init) ?? id
        self.present = present
        self.graphics = graphics
        self.storage = storage
    }

    private enum CodingKeys: String, CodingKey { case id, vmID = "vm_id", state, name, present, graphics, storage }
    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        // The CLI envelope uses id. The supervisor's direct RPC fallback uses vm_id.
        let id = try fields.decodeIfPresent(String.self, forKey: .id) ?? fields.decode(String.self, forKey: .vmID)
        let state = try fields.decodeIfPresent(String.self, forKey: .state) ?? "unknown"
        self.init(id: id, state: state, name: try fields.decodeIfPresent(String.self, forKey: .name),
                  present: try fields.decodeIfPresent(Bool.self, forKey: .present) ?? (state != "missing"),
                  graphics: try fields.decodeIfPresent(Bool.self, forKey: .graphics) ?? false,
                  storage: try? fields.decode(StoragePlace.self, forKey: .storage))
    }
}

public struct VMInspection: Equatable, Sendable {
    public let vm: ProjectVM
    public let instanceID: String?
    public let cpus: Int?
    public let memoryMiB: Int?
    /// Settings for the next boot can differ from the active helper's devices.
    public let configuredGraphics: Bool
    public let agentState: String?
    public let ips: [String]
    public let roles: [String]
    public let capabilities: Set<String>?
    public let journalUnits: [String]
    public let inspectJSON: String
    public var guestReady: Bool {
        vm.present && vm.state == "running" && agentError == nil && (agentState == nil || agentState == "ready")
    }
    public func supports(_ capability: String) -> Bool {
        guestReady && (capabilities?.contains(capability) ?? true)
    }
    public let agentError: String?
    public let warnings: [String]

    public init(vm: ProjectVM, cpus: Int? = nil, memoryMiB: Int? = nil, configuredGraphics: Bool? = nil, agentState: String? = nil,
                ips: [String] = [], roles: [String] = [], agentError: String? = nil, warnings: [String] = [],
                capabilities: Set<String>? = nil, journalUnits: [String] = [], inspectJSON: String = "", instanceID: String? = nil) {
        self.instanceID = instanceID
        self.capabilities = capabilities
        self.journalUnits = journalUnits
        self.inspectJSON = inspectJSON
        self.vm = vm
        self.cpus = cpus
        self.memoryMiB = memoryMiB
        self.configuredGraphics = configuredGraphics ?? vm.graphics
        self.agentState = agentState
        self.ips = ips
        self.roles = roles
        self.agentError = agentError
        self.warnings = warnings
    }
}

public struct GuestLogSource: Hashable, Identifiable, Sendable {
    public enum Kind: Sendable { case iwatch, journald }
    public let name: String
    public let kind: Kind
    public var id: String { name }
    public init(name: String, kind: Kind = .iwatch) {
        self.name = name
        self.kind = kind
    }
}

public struct GuestLogLine: Decodable, Equatable, Identifiable, Sendable {
    /// Journald entries carry a stable cursor. Publisher indexes are ordered
    /// per session. Anything else is unique per received event.
    public enum ID: Hashable, Sendable {
        case cursor(String), indexed(session: Int?, index: Int), unindexed(UUID)
    }
    public let id: ID
    public let text: String
    public let index: Int?
    public let session: Int?
    public let source: String?
    public let level: String?
    public let ts: String?
    public let fields: [String: String]

    public init(text: String, index: Int? = nil, session: Int? = nil, source: String? = nil,
                level: String? = nil, ts: String? = nil, fields: [String: String] = [:]) {
        self.text = text
        self.index = index
        self.session = session
        self.source = source
        self.level = level
        self.ts = ts
        self.fields = fields
        if let cursor = fields["__CURSOR"], !cursor.isEmpty {
            id = .cursor(cursor)
        } else {
            id = index.map { .indexed(session: session, index: $0) } ?? .unindexed(UUID())
        }
    }

    private enum CodingKeys: CodingKey { case text, index, session, source, level, ts, fields }
    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(text: try fields.decode(String.self, forKey: .text).withoutTerminalCodes,
                  index: try fields.decodeIfPresent(Int.self, forKey: .index),
                  session: try fields.decodeIfPresent(Int.self, forKey: .session),
                  source: try fields.decodeIfPresent(String.self, forKey: .source),
                  level: try fields.decodeIfPresent(String.self, forKey: .level),
                  ts: try fields.decodeIfPresent(String.self, forKey: .ts),
                  fields: try fields.decodeIfPresent([String: String].self, forKey: .fields) ?? [:])
    }
}

public protocol ProjectAPI: Sendable {
    func listProjects() async throws -> [SupervisorProject]
    func openProject(folder: URL) async throws -> SupervisorProject
    func listVMs(project: SupervisorProject?) async throws -> [ProjectVM]
    func inspectVM(_ id: String) async throws -> VMInspection
    func logSources(vmID: String) async throws -> [GuestLogSource]
    func olderLogLines(vmID: String, source: String, before: Int) async throws -> [GuestLogLine]
    /// Each (re)connect calls `onOpen`, then the stream replays its buffered
    /// tail as ordinary lines before live lines follow.
    func subscribeLogs(vmID: String, source: String,
                       onDisconnect: @Sendable (any Error) async -> Void,
                       onOpen: @Sendable () async throws -> Void,
                       onLine: @Sendable (GuestLogLine) async throws -> Void) async throws
}

extension ProjectAPI {
    public func subscribeLogs(vmID: String, source: String,
                              onOpen: @Sendable () async throws -> Void,
                              onLine: @Sendable (GuestLogLine) async throws -> Void) async throws {
        try await subscribeLogs(vmID: vmID, source: source, onDisconnect: { _ in },
                                onOpen: onOpen, onLine: onLine)
    }
}

extension SupervisorClient: ProjectAPI {
    public func listProjects() async throws -> [SupervisorProject] {
        struct Registry: Decodable { let stacks: [SupervisorProject] }
        return try await get("/v1/stacks", as: Registry.self).stacks
    }

    public func openProject(folder: URL) async throws -> SupervisorProject {
        guard folder.isFileURL else { throw ProjectReadError.invalidFolder }
        let directory = folder.standardizedFileURL.resolvingSymlinksInPath()
        let path = directory.path
        let registry = try await listProjects()
        func sameDirectory(_ item: SupervisorProject) -> Bool {
            URL(fileURLWithPath: item.path).standardizedFileURL.resolvingSymlinksInPath().path == path
        }
        if let existing = registry.first(where: sameDirectory) { return existing }
        let config = directory.appendingPathComponent("hypernetwork.config.yaml").resolvingSymlinksInPath()
        guard (try? config.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw ProjectReadError.invalidFolder
        }
        // The REST registry upserts by ID and defaults to the folder basename. A
        // path-derived explicit ID keeps two simultaneous, same-name opens separate.
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        let key = "native-" + digest
        let id = registry.contains(where: { $0.id == key }) ? UUID().uuidString.lowercased() : key
        let body = try JSONEncoder().encode(["path": path, "name": directory.lastPathComponent, "id": id])
        do {
            guard case let .json(data) = try await request(.post, path: "/v1/stacks", body: body) else {
                throw SupervisorProtocolError.unexpectedResponse
            }
            let registered = try JSONDecoder().decode(SupervisorProject.self, from: data)
            guard sameDirectory(registered) else { throw SupervisorProtocolError.unexpectedResponse }
            return registered
        } catch {
            try Task.checkCancellation()
            // A second client could register the path first, or the reply could be lost.
            // Re-read once to identify the accepted registration. Never repeat the POST.
            let status = (error as? SupervisorAPIError)?.status
            if status == 409 || status == 500 || Self.isTransient(error),
               let existing = try? await listProjects().first(where: sameDirectory) { return existing }
            throw error
        }
    }

    public func listVMs(project: SupervisorProject?) async throws -> [ProjectVM] {
        guard let project else { return try await runtimeVMs().rows }
        async let inventory = runtimeVMs()
        var status: StackInventory?
        do {
            let bundle = try await get("/v1/stacks/\(Self.segment(project.id))/status", as: StackBundle.self)
            status = bundle.sections?.stack?.data
        } catch let error as SupervisorAPIError where error.status == 404 || error.status == 501 {
            // Older supervisors can supply runtime inventory without a stack status bundle.
        }
        let namespace: String?
        if let configured = status?.project, !configured.isEmpty {
            namespace = configured
        } else if let stackID = status?.stack_id, let colon = stackID.firstIndex(of: ":") {
            namespace = String(stackID[..<colon])
        } else {
            // Display names are not unique. On older servers only infer membership
            // by name if exactly one registered project has that name.
            let matches = try await listProjects().filter { $0.name == project.name }
            namespace = matches.count == 1 && matches[0].id == project.id ? project.name : nil
            if namespace == nil && status?.items == nil { throw ProjectReadError.ambiguousInventory }
        }
        var rows: [String: ProjectVM] = [:]
        let runtime = try await inventory
        for declared in status?.items ?? [] {
            // Stack health synthesizes "stopped" even for declarations without
            // bundles. Only the worker inventory includes all on-disk bundles.
            let id = declared.id.contains("/") ? declared.id : namespace.map { $0 + "/" + declared.id } ?? declared.id
            if let namespace, !id.hasPrefix(namespace + "/") { continue }
            rows[id] = ProjectVM(id: id, state: runtime.includesBundles ? "missing" : declared.state,
                                 name: declared.name, present: !runtime.includesBundles && declared.present,
                                 graphics: declared.graphics, storage: declared.storage)
        }
        for vm in runtime.rows {
            let belongs = namespace.map { vm.id.hasPrefix($0 + "/") } ?? false
            if belongs || rows[vm.id] != nil {
                rows[vm.id] = ProjectVM(id: vm.id, state: vm.state, name: rows[vm.id]?.name ?? vm.name,
                                        present: vm.present, graphics: vm.graphics, storage: vm.storage ?? rows[vm.id]?.storage)
            }
        }
        return rows.values.sorted { $0.id < $1.id }
    }

    func runtimeVMs() async throws -> (rows: [ProjectVM], includesBundles: Bool) {
        struct Inventory: Decodable { let vms: [ProjectVM] }
        guard case let .json(data) = try await request(path: "/v1/vms") else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        let decoder = JSONDecoder()
        // REST falls back to the raw RPC array when its CLI worker cannot provide a list.
        if let wrapped = try? decoder.decode(Inventory.self, from: data) { return (wrapped.vms, true) }
        return (try decoder.decode([ProjectVM].self, from: data), false)
    }

    public func inspectVM(_ id: String) async throws -> VMInspection {
        guard case let .json(bytes) = try await request(path: "/v1/vms/\(Self.segment(id))") else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        let response = try JSONDecoder().decode(InspectEnvelope.self, from: bytes)
        let pretty = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: bytes),
                                                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let vm = response.vm
        guard vm.id == id else { throw SupervisorProtocolError.unexpectedResponse }
        return VMInspection(vm: ProjectVM(id: vm.id, state: vm.state ?? "unknown", graphics: vm.graphics ?? false,
                                          storage: vm.storage),
                            cpus: vm.resources?.cpus, memoryMiB: vm.resources?.memory_mib,
                            configuredGraphics: vm.resources?.graphics ?? false,
                            agentState: response.agent?.state, ips: response.networks?.compactMap(\.ip) ?? [],
                            roles: vm.roles ?? [], agentError: response.agent?.error, warnings: response.warnings ?? [],
                            capabilities: response.agent?.capabilities, journalUnits: response.logs?.journald ?? [],
                            inspectJSON: String(decoding: pretty, as: UTF8.self), instanceID: response.identity?.instance_id)
    }

    public func logSources(vmID: String) async throws -> [GuestLogSource] {
        struct Service: Decodable { let name: String; let kind: String }
        struct Publishers: Decodable { let services: [Service] }
        let publishers = try await get("/v1/vms/\(Self.segment(vmID))/guest-services", as: Publishers.self)
        return Set(publishers.services.filter { $0.kind == "iwatch" }.map(\.name)).sorted()
            .map { GuestLogSource(name: $0) }
    }

    public func olderLogLines(vmID: String, source: String, before: Int) async throws -> [GuestLogLine] {
        let path = Self.guestLogsPath(vmID: vmID, source: source) + "?before=\(before)&limit=100"
        return try await logLines(path: path)
    }

    private func logLines(path: String) async throws -> [GuestLogLine] {
        struct Snapshot: Decodable { let lines: [GuestLogLine] }
        guard case let .json(data) = try await request(path: path) else {
            throw SupervisorProtocolError.invalidLogSnapshot
        }
        let decoder = JSONDecoder()
        if let snapshot = try? decoder.decode(Snapshot.self, from: data) { return snapshot.lines }
        guard let lines = try? decoder.decode([GuestLogLine].self, from: data) else {
            throw SupervisorProtocolError.invalidLogSnapshot
        }
        return lines
    }

    public func subscribeLogs(vmID: String, source: String,
                              onDisconnect: @Sendable (any Error) async -> Void,
                              onOpen: @Sendable () async throws -> Void,
                              onLine: @Sendable (GuestLogLine) async throws -> Void) async throws {
        // The stream replays its own tail. A separate JSON snapshot is capped
        // by the guest proxy and ignores `tail` on some publishers.
        try await subscribe(path: Self.guestLogsPath(vmID: vmID, source: source) + "/sse?tail=400",
                            onDisconnect: onDisconnect, onSnapshot: onOpen) { event in
            guard event.type == "line" || event.type == "message" else { return }
            guard let line = try? JSONDecoder().decode(GuestLogLine.self, from: Data(event.data.utf8)) else {
                throw SupervisorProtocolError.invalidLogEvent
            }
            try await onLine(line)
        }
    }

    private static func guestLogsPath(vmID: String, source: String) -> String {
        "/v1/vms/\(segment(vmID))/guest-services/\(segment(source))/api/logs"
    }
}

enum ProjectReadError: String, LocalizedError {
    case invalidFolder = "Der Projektordner muss eine hypernetwork.config.yaml enthalten."
    case ambiguousInventory = "Der Supervisor konnte die VMs diesem Projekt nicht eindeutig zuordnen."
    var errorDescription: String? { rawValue }
}

private struct StackInventory: Decodable {
    let project: String?
    let stack_id: String?
    let items: [ProjectVM]?
}

private struct StackBundle: Decodable {
    struct Sections: Decodable {
        struct Stack: Decodable { let data: StackInventory? }
        let stack: Stack?
    }
    let sections: Sections?
}

private struct InspectEnvelope: Decodable {
    struct Identity: Decodable { let instance_id: String? }
    let identity: Identity?
    struct VM: Decodable {
        struct Resources: Decodable { let cpus: Int?; let memory_mib: Int?; let graphics: Bool? }
        let graphics: Bool?
        let id: String
        let state: String?
        let roles: [String]?
        let resources: Resources?
        let storage: StoragePlace?
    }
    struct Agent: Decodable { let state: String?; let error: String?; let capabilities: Set<String>? }
    struct Logs: Decodable { let journald: [String]? }
    let logs: Logs?
    struct Network: Decodable { let ip: String? }
    let vm: VM
    let agent: Agent?
    let networks: [Network]?
    let warnings: [String]?
}
