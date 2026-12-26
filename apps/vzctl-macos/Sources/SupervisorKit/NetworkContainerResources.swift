import Foundation

public struct NetworkResource: Identifiable, Sendable {
    public let name: String
    public let project: String?
    public let cidr: String?
    public let backend: String?
    public let state: String?
    public let attachments: Int?
    public let attachmentVMs: [String]
    public let isDefault: Bool
    /// The registered stack whose hypernetwork.config.yaml declares this
    /// network. Such networks change in the topology, not on the host page.
    public let declaredIn: SupervisorProject?
    fileprivate let deleteID: String?
    public var id: String { [project, name].compactMap { $0 }.joined(separator: "/") }
    public var canDelete: Bool { deleteID != nil && attachments == 0 && !isDefault && declaredIn == nil }
    /// The supervisor cannot tell this row apart from another with the same name.
    public var isAmbiguous: Bool { deleteID == nil || attachments == nil }
}

public struct NetworkResources: Sendable {
    public let networks: [NetworkResource]
    public let defaultName: String?
    public let defaultCIDR: String?
}

public struct ProjectContainer: Decodable, Identifiable, Sendable {
    public let id: String
    public let names: String?
    public let image: String?
    public let status: String?
    public let state: String?
    public let ports: String?
    public let ip: String?
    /// Origin from the container's labels; nil from CLIs older than this field.
    public let source: ContainerSource?
    public let composeProject: String?
    public let service: String?
    /// Config-relative build context of a stack container built from a Dockerfile.
    public let builtFrom: String?
    public var running: Bool {
        [state, status].compactMap { $0?.lowercased() }.contains { $0 == "running" || $0.hasPrefix("up") }
    }
}

/// Where a container comes from. Values a newer CLI adds read as `.manual`.
public enum ContainerSource: String, Decodable, Sendable {
    case stack, compose, manual

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .manual
    }
}

public enum ContainerHostState: Equatable, Sendable { case missing, inactive(String), running(vmID: String) }
public struct ContainerResources: Sendable {
    public let projectName: String
    public let host: ContainerHostState
    public let containers: [ProjectContainer]

    public func container(matching id: String) -> ProjectContainer? {
        if let exact = containers.first(where: { $0.id == id }) { return exact }
        guard !id.isEmpty else { return nil }
        // docker run returns the full ID, while docker ps usually returns 12 characters.
        let matches = containers.filter { !$0.id.isEmpty && (id.hasPrefix($0.id) || $0.id.hasPrefix(id)) }
        return matches.count == 1 ? matches.first : nil
    }
}
public struct ContainerRunRequest: Encodable, Sendable {
    public var image: String
    public var name: String?
    public var env: [String]
    public var ports: [String]
    /// `volume:/path` or `/mac/folder:/path`.
    public var volumes: [String]
    public var cmd: [String]
    public init(image: String, name: String? = nil, env: [String] = [], ports: [String] = [], volumes: [String] = [],
                cmd: [String] = []) {
        self.image = image
        self.name = name
        self.env = env
        self.ports = ports
        self.volumes = volumes
        self.cmd = cmd
    }
}
public enum ContainerAction: String, Sendable { case start, stop, restart, remove }

private enum ResourceIssue {
    static let scope = NativeMessage("Das Projekt lässt sich keinem eindeutigen Laufzeit-Kontext zuordnen.",
                                     "The project could not be matched to a unique runtime context.")
    static let network = NativeMessage("Das Netz fehlt, ist belegt oder lässt sich nicht eindeutig zuordnen.",
                                       "The network is missing, in use, or ambiguous.")
    static let dockerHost = NativeMessage("Mehrere Docker-VMs im Projekt. Der Docker-Kontext ist nicht eindeutig.",
                                          "Multiple Docker VMs in the project make the Docker context ambiguous.")
}

private struct Net: Decodable {
    let id: String?
    let name: String
    let cidr: String?
    let project: String?
    let backend: String?
    let runtime_state: String?
}
private struct Attachment: Decodable {
    let network_id: String?
    let network: String?
    let network_name: String?
    let vm_id: String?
    let project: String?
}
private struct NetRows: Decodable {
    let networks: [Net]
    enum CodingKeys: CodingKey { case networks }
    init(from decoder: any Decoder) throws {
        if (try? decoder.unkeyedContainer()) != nil {
            networks = try [Net](from: decoder)
        } else {
            let obj = try decoder.container(keyedBy: CodingKeys.self)
            networks = try obj.decode([Net].self, forKey: .networks)
        }
    }
}

private struct NetSnapshot: Decodable {
    let networks: [Net]
    let attachments: [Attachment]
    enum CodingKeys: CodingKey { case attachments }

    init(from decoder: any Decoder) throws {
        networks = try NetRows(from: decoder).networks
        let obj = try? decoder.container(keyedBy: CodingKeys.self)
        attachments = try obj?.decodeIfPresent([Attachment].self, forKey: .attachments) ?? []
    }
}

extension SupervisorClient {
    func networkCount() async throws -> Int {
        try await get("/v1/nets", as: NetRows.self).networks.count
    }

    private func runtimeProject(for project: SupervisorProject) async throws -> String {
        struct Status: Decodable {
            struct Sections: Decodable {
                struct Stack: Decodable {
                    struct Inventory: Decodable { let project: String?; let stack_id: String? }
                    let data: Inventory?
                }
                let stack: Stack?
            }
            let sections: Sections?
        }
        do {
            let bundle = try await get("/v1/stacks/\(Self.segment(project.id))/status", as: Status.self)
            if let data = bundle.sections?.stack?.data {
                if let scope = data.project, !scope.isEmpty { return scope }
                if let stack = data.stack_id, let colon = stack.firstIndex(of: ":"), colon != stack.startIndex {
                    return String(stack[..<colon])
                }
            }
        } catch let error as SupervisorAPIError where error.status == 404 || error.status == 501 {}
        let matches = try await listProjects().filter { $0.name == project.name }
        guard matches.count == 1, matches[0].id == project.id else { throw ResourceIssue.scope }
        return project.name
    }

    public func networkResources(project: SupervisorProject?) async throws -> NetworkResources {
        let scope: String?
        if let project { scope = try await runtimeProject(for: project) } else { scope = nil }
        async let snapshot = get("/v1/nets", as: NetSnapshot.self)
        async let defaultNet = get("/v1/nets/default", as: Net?.self)
        async let declarations = declaredNetworks(project)
        let (all, standard) = try await (snapshot, defaultNet)
        let declared = await declarations
        // Resolve against the complete host inventory. Filtering first would
        // make an ambiguous legacy short name appear unique inside a project.
        let byName = Dictionary(grouping: all.networks.indices, by: { all.networks[$0].name })
        let byID = Dictionary(grouping: all.networks.indices, by: { all.networks[$0].id ?? all.networks[$0].name })
        var counts: [Int: Int] = [:]
        var attachedVMs: [Int: [String]] = [:]
        var ambiguous: Set<Int> = []
        for attachment in all.attachments {
            let matches: [Int]
            if let id = attachment.network_id {
                matches = byID[id] ?? []
            } else if let name = attachment.network_name ?? attachment.network {
                matches = (byName[name] ?? []).filter { attachment.project == nil || all.networks[$0].project == attachment.project }
            } else { continue }
            if matches.count == 1, let index = matches.first {
                counts[index, default: 0] += 1
                if let vm = attachment.vm_id { attachedVMs[index, default: []].append(vm) }
            } else {
                ambiguous.formUnion(matches)
            }
        }
        let rows = all.networks.enumerated().compactMap { index, net -> NetworkResource? in
            guard scope == nil || net.project == scope else { return nil }
            let key = net.id ?? net.name
            let isUnique = byID[key]?.count == 1 && (net.id != nil || byName[net.name]?.count == 1)
            let deleteID = isUnique ? key : nil
            let isDefault = standard.map { value in
                if let a = value.id, let b = net.id { return a == b && deleteID != nil }
                return value.project == nil && net.project == nil && net.name == (value.id ?? value.name) && deleteID != nil
            } ?? false
            let owner = net.project.flatMap { declared[$0] }.flatMap { $0.networks.contains(net.name) ? $0.registry : nil }
            return NetworkResource(name: net.name, project: net.project, cidr: net.cidr, backend: net.backend,
                                   state: net.runtime_state, attachments: ambiguous.contains(index) ? nil : counts[index, default: 0],
                                   attachmentVMs: attachedVMs[index, default: []].sorted(),
                                   isDefault: isDefault, declaredIn: owner, deleteID: deleteID)
        }
        let visibleDefault = standard.flatMap { net in
            net.project == nil || scope == nil || net.project == scope ? net : nil
        }
        return NetworkResources(networks: rows, defaultName: visibleDefault?.name, defaultCIDR: visibleDefault?.cidr)
    }

    /// Declared network names per runtime project (spec.project). A stack
    /// whose configuration cannot be read is left out; its networks stay
    /// orphan candidates, as before.
    private func declaredNetworks(_ selected: SupervisorProject?) async -> [String: (registry: SupervisorProject, networks: Set<String>)] {
        let stacks: [SupervisorProject]
        if let selected { stacks = [selected] } else { stacks = (try? await listProjects()) ?? [] }
        return await withTaskGroup(of: (String, SupervisorProject, Set<String>)?.self) { group in
            for stack in stacks {
                group.addTask {
                    guard let config = try? await self.vmConfiguration(stack).config else { return nil }
                    return (config.project, stack, Set(config.declaredNetworks ?? config.networks))
                }
            }
            var result: [String: (registry: SupervisorProject, networks: Set<String>)] = [:]
            for await entry in group {
                if let (project, registry, networks) = entry { result[project] = (registry, networks) }
            }
            return result
        }
    }

    public func deleteNetwork(_ row: NetworkResource) async throws {
        guard row.canDelete, let key = row.deleteID else { throw ResourceIssue.network }
        let scope = row.project.map { "?project=" + Self.segment($0) } ?? ""
        _ = try await request(.delete, path: "/v1/nets/" + Self.segment(key) + scope)
    }

    public func containerResources(project: SupervisorProject) async throws -> ContainerResources {
        try await containerResources(scope: runtimeProject(for: project))
    }

    /// Containers of the one Docker VM of runtime project `scope`; a Docker
    /// VM that is not running is reported, never started.
    func containerResources(scope: String) async throws -> ContainerResources {
        struct VM: Decodable {
            let id: String?
            let vm_id: String?
            let roles: [String]?
            let state: String?
        }
        struct Inventory: Decodable { let vms: [VM] }
        guard case let .json(data) = try await request(path: "/v1/vms") else { throw SupervisorProtocolError.unexpectedResponse }
        let decoder = JSONDecoder()
        let rows: [VM]
        if let inventory = try? decoder.decode(Inventory.self, from: data) { rows = inventory.vms }
        else { rows = try decoder.decode([VM].self, from: data) }
        var host: ContainerHostState = .missing
        for vm in rows {
            guard let id = vm.id ?? vm.vm_id else { continue }
            let components = id.split(separator: "/", omittingEmptySubsequences: false)
            guard components.count == 2, components[0] == scope, !components[1].isEmpty else { continue }
            let roles: [String]
            if let known = vm.roles { roles = known } else { roles = try await inspectVM(id).roles }
            guard roles.contains("docker") else { continue }
            let state = vm.state ?? "unknown"
            guard host == .missing else { throw ResourceIssue.dockerHost }
            host = state == "running" ? .running(vmID: id) : .inactive(state)
        }
        guard case .running = host else { return ContainerResources(projectName: scope, host: host, containers: []) }
        struct Reply: Decodable {
            struct Summary: Decodable { let containers: [ProjectContainer]? }
            let summary: Summary?
            let containers: [ProjectContainer]?
        }
        let response = try await get(containersPath(scope), as: Reply.self)
        guard let containers = response.summary?.containers ?? response.containers else { throw SupervisorProtocolError.unexpectedResponse }
        return ContainerResources(projectName: scope, host: host, containers: containers)
    }

    private func containersPath(_ project: String) -> String { "/v1/projects/" + Self.segment(project) + "/containers" }

    public func inspectContainer(projectName: String, id: String) async throws -> String {
        guard case let .json(data) = try await request(path: containersPath(projectName) + "/" + Self.segment(id)),
              let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inspect = ((envelope["summary"] as? [String: Any])?["inspect"] ?? envelope["inspect"]) as? [String: Any]
        else { throw SupervisorProtocolError.unexpectedResponse }
        return String(decoding: try JSONSerialization.data(withJSONObject: inspect, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self)
    }

    /// `remove` also ends a running container; its volumes stay.
    public func updateContainer(_ action: ContainerAction, projectName: String, id: String) async throws {
        let path = containersPath(projectName) + "/" + Self.segment(id)
        if action == .remove { _ = try await request(.delete, path: path + "?force=true") }
        else { _ = try await request(.post, path: path + "/" + action.rawValue) }
    }

    public func runContainer(_ input: ContainerRunRequest, projectName: String) async throws -> String {
        struct Reply: Decodable {
            struct Summary: Decodable { let container_id: String }
            let summary: Summary
        }
        guard case let .json(data) = try await request(.post, path: containersPath(projectName), body: JSONEncoder().encode(input))
        else { throw SupervisorProtocolError.unexpectedResponse }
        let id = try JSONDecoder().decode(Reply.self, from: data).summary.container_id
        guard !id.isEmpty else { throw SupervisorProtocolError.unexpectedResponse }
        return id
    }
}
