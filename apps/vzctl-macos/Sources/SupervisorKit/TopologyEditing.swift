import Foundation

public extension TopologyDocument {
    struct VMChanges: Equatable, Sendable {
        public var cpus: Int?
        public var memory, disk: String?
        public var graphics: Bool?
        public var roles, dependsOn: [String]?
        public init(cpus: Int? = nil, memory: String? = nil, disk: String? = nil, graphics: Bool? = nil,
                    roles: [String]? = nil, dependsOn: [String]? = nil) {
            self.graphics = graphics
            self.cpus = cpus; self.memory = memory; self.disk = disk; self.roles = roles; self.dependsOn = dependsOn
        }
    }

    struct NetworkChanges: Equatable, Sendable {
        public var cidr, mode, backend: String?
        public var dhcp, natEgress: Bool?
        public init(cidr: String? = nil, mode: String? = nil, dhcp: Bool? = nil, natEgress: Bool? = nil, backend: String? = nil) {
            self.cidr = cidr; self.mode = mode; self.dhcp = dhcp; self.natEgress = natEgress; self.backend = backend
        }
    }

    // MARK: Suggestions

    static func isValidName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$"#, options: .regularExpression) == name.startIndex..<name.endIndex
    }

    static func isValidCIDR(_ text: String) -> Bool { TopologyCIDR(text) != nil }

    func uniqueNetworkName(_ base: String = "net") -> String { Self.unique(base, networks.map(\.name)) }
    func uniqueVMName(_ base: String) -> String { Self.unique(base, vms.map(\.name)) }

    private static func unique(_ base: String, _ used: [String]) -> String {
        guard used.contains(base) else { return base }
        return (2...).lazy.map { "\(base)-\($0)" }.first { !used.contains($0) }!
    }

    /// The next 10.x.0.0/24 that overlaps no declared network.
    func suggestedCIDR() -> String {
        let used = networks.compactMap { TopologyCIDR($0.cidr) }
        let offsets = (networks.count...networks.count + 256).map { 80 + $0 * 10 }
        for second in offsets.map({ $0 % 256 }) + Array(0...255) {
            let candidate = TopologyCIDR("10.\(second).0.0/24")!
            if !used.contains(where: candidate.overlaps) { return candidate.description }
        }
        return "172.31.0.0/24"
    }

    /// Next free guest IP (.10+), or .2 for Docker networks.
    func nextIP(on name: String) throws -> String {
        guard let network = network(name) else { throw Self.networkMissing(name) }
        guard let cidr = TopologyCIDR(network.cidr) else { throw NativeMessage("Ungültiges CIDR \(network.cidr)", "Invalid CIDR \(network.cidr)") }
        let used = Set(vms.flatMap(\.nics).filter { $0.network == name }.map(\.ip))
        if network.isDocker {
            let ip = cidr.address(2)
            guard cidr.contains(ip) else { throw NativeMessage("Kein Router-.2 in \(name)", "No router .2 in \(name)") }
            guard !used.contains(ip) else {
                throw NativeMessage("Docker-Netz \(name) hat bereits einen Owner (.2)", "Docker network \(name) already has an owner (.2)")
            }
            return ip
        }
        // The first free address is among the first used.count + 1 candidates.
        // A subnet can be wider than /24, or have no free guest address at all.
        for host in 10...(10 + used.count) {
            guard host < Int(~cidr.mask) - 2 else { break }
            let ip = cidr.address(host)
            if !used.contains(ip) { return ip }
        }
        throw NativeMessage("Kein freier IP-Slot in \(name)", "No free IP slot in \(name)")
    }

    // MARK: Networks

    mutating func createNetwork(_ name: String, cidr: String, mode: String = "shared", natEgress: Bool = true, backend: String = "vmnet") throws {
        let name = try Self.checkedName(name)
        guard network(name) == nil else { throw NativeMessage("Netz \(name) existiert", "Network \(name) exists") }
        let docker = backend == "docker"
        try edit {
            try $0.set(["spec", "networks", .key(name)], .mapping([
                .init("cidr", .string(cidr)), .init("mode", .string(mode)), .init("dhcp", .bool(false)),
                .init("natEgress", .bool(natEgress && !docker)), .init("backend", .string(backend)),
            ]))
        }
        if docker || !natEgress { try ensurePolicy(for: name) }
    }

    mutating func updateNetwork(_ name: String, _ changes: NetworkChanges) throws {
        guard let old = network(name) else { throw Self.networkMissing(name) }
        var next = old
        next.cidr = changes.cidr ?? next.cidr
        next.mode = changes.mode ?? next.mode
        next.backend = changes.backend ?? next.backend
        next.dhcp = changes.dhcp ?? next.dhcp
        next.natEgress = changes.natEgress ?? next.natEgress
        if next.isDocker { next.dhcp = false; next.natEgress = false }
        let path: YAMLPath = ["spec", "networks", .key(name)]
        try edit {
            if next.cidr != old.cidr { try $0.set(path + ["cidr"], .string(next.cidr)) }
            if next.mode != old.mode { try $0.set(path + ["mode"], .string(next.mode)) }
            if next.dhcp != old.dhcp { try $0.set(path + ["dhcp"], .bool(next.dhcp)) }
            if next.natEgress != old.natEgress { try $0.set(path + ["natEgress"], .bool(next.natEgress)) }
            if next.backend != old.backend { try $0.set(path + ["backend"], .string(next.backend)) }
            if !next.natEgress { try $0.layout.remove { $0 == "igw:" + name } }
        }
        if !next.natEgress { try ensurePolicy(for: name) }
    }

    mutating func renameNetwork(_ old: String, to newName: String) throws {
        let name = try Self.checkedName(newName)
        guard old != name else { return }
        guard network(old) != nil else { throw Self.networkMissing(old) }
        guard network(name) == nil else { throw NativeMessage("Netz \(name) existiert bereits", "Network \(name) already exists") }
        try edit { editor in
            try editor.rename(["spec", "networks", .key(old)], to: name)
            try editor.replace(["spec", "vms", .any, "networks", .any, "name"], old, name)
            try editor.replace(["spec", "routes", .any, "from"], old, name)
            try editor.replace(["spec", "routes", .any, "to"], old, name)
            try editor.replace(["spec", "policies", .any, "network"], old, name)
            try editor.replace(["spec", "policies", .any, "allow", .any, "to"], old, name)
            try editor.replace(["spec", "kubernetes", "clusters", .any, "network"], old, name)
            try editor.layout.rename { key in
                for prefix in ["net:", "igw:", "uplink:"] where key == prefix + old { return prefix + name }
                let parts = key.split(separator: ":", omittingEmptySubsequences: false)
                return parts.count == 3 && parts[0] == "attach" && parts[2] == old ? "attach:\(parts[1]):\(name)" : nil
            }
        }
    }

    // MARK: VMs

    private static func checkSizes(memory: String?, disk: String?) throws {
        if let memory, !VMEditFields.acceptsMemory(memory) {
            throw NativeMessage("Mindestens 256 MiB angeben, z. B. 2048MiB.", "Enter at least 256 MiB, e.g. 2048MiB.")
        }
        if let disk, !VMEditFields.acceptsDisk(disk) {
            throw NativeMessage("Plattengröße in GiB oder TiB angeben, z. B. 20G.", "Enter a disk size in GiB or TiB, e.g. 20G.")
        }
    }

    mutating func createVM(_ name: String, network: String? = nil, roles: [String] = [], cpus: Int = 2,
                           memory: String = "2048MiB", disk: String = "20G", image: String? = nil) throws {
        let name = try Self.checkedName(name)
        try Self.checkSizes(memory: memory, disk: disk)
        guard vm(name) == nil else { throw NativeMessage("VM \(name) existiert", "VM \(name) exists") }
        guard let target = network.flatMap({ self.network($0)?.name }) ?? networks.first?.name else {
            throw NativeMessage("Kein Netzwerk vorhanden — zuerst Netz anlegen", "No network — create a network first")
        }
        let nic = NIC(network: target, ip: try nextIP(on: target))
        let image = image ?? images.first ?? "ubuntu-base"
        try edit {
            try $0.set(["spec", "vms", .key(name)], .mapping([
                .init("from", .string(image)), .init("clone", .string("linked")), .init("disk", .string(disk)),
                .init("cpus", .int(cpus)), .init("memory", .string(memory)), .init("networks", .sequence([nic.value])),
                .init("dependsOn", .sequence([])), .init("roles", .strings(roles)), .init("requires", .sequence([])),
                .init("ports", .sequence([])), .init("mounts", .sequence([])),
            ]))
        }
    }

    mutating func updateVM(_ name: String, _ changes: VMChanges) throws {
        guard let old = vm(name) else { throw Self.vmMissing(name) }
        try Self.checkSizes(memory: changes.memory == old.memory ? nil : changes.memory,
                            disk: changes.disk == old.disk ? nil : changes.disk)
        let path: YAMLPath = ["spec", "vms", .key(name)]
        let diskKey = config.value(at: path)?["dataDisk"] == nil ? "disk" : "dataDisk"
        try edit {
            if let cpus = changes.cpus, cpus != old.cpus { try $0.set(path + ["cpus"], .int(cpus)) }
            if let memory = changes.memory, memory != old.memory { try $0.set(path + ["memory"], .string(memory)) }
            if let graphics = changes.graphics, graphics != old.graphics { try $0.set(path + ["graphics"], .bool(graphics)) }
            if let disk = changes.disk, disk != old.disk { try $0.set(path + [.key(diskKey)], .string(disk)) }
            if let roles = changes.roles, roles != old.roles { try $0.set(path + ["roles"], .strings(roles)) }
            if let depends = changes.dependsOn, depends != old.dependsOn { try $0.set(path + ["dependsOn"], .strings(depends)) }
        }
    }

    mutating func renameVM(_ old: String, to newName: String) throws {
        let name = try Self.checkedName(newName)
        guard old != name else { return }
        guard vm(old) != nil else { throw Self.vmMissing(old) }
        guard vm(name) == nil else { throw NativeMessage("VM \(name) existiert bereits", "VM \(name) already exists") }
        try edit { editor in
            try editor.rename(["spec", "vms", .key(old)], to: name)
            for pattern in Self.vmReferences { try editor.replace(pattern, old, name) }
            try editor.rewrite(["spec", "ports", .any]) { text in
                TopologyPort(text, scoped: false).flatMap { $0.vm == old ? $0.renaming(text, to: name) : nil }
            }
            try editor.rewrite(["spec", "ingress", "routes", .any, "to"]) { text in
                text.hasPrefix(old + ":") && old != "oidc" ? name + text.dropFirst(old.count) : nil
            }
            if old != "host" { try editor.replace(["spec", "observability", "probes", .any, "from"], old, name) }
            try editor.layout.rename { key in
                if key == "vm:" + old { return "vm:" + name }
                let prefix = "attach:" + old + ":"
                return key.hasPrefix(prefix) ? "attach:" + name + ":" + key.dropFirst(prefix.count) : nil
            }
        }
    }

    private static var vmReferences: [[YAMLPattern]] {
        [["spec", "vms", .any, "dependsOn", .any], ["spec", "routes", .any, "via"], ["spec", "policies", .any, "via"],
         ["spec", "observability", "dataSources", .any, "via"], ["spec", "observability", "dataSources", .any, "entries", .any, "via"],
         ["spec", "kubernetes", "clusters", .any, "server"], ["spec", "kubernetes", "clusters", .any, "agents", .any],
         ["spec", "serviceProviders", .any, "via"], ["spec", "serviceClaims", .any, "backend", "vm"],
         ["spec", "serviceClaims", .any, "consumers", .any, "vm"]]
    }

    /// References outside the topology that deleting a VM leaves behind.
    func remainingReferences(toVM name: String) -> [String] {
        var found: [String] = []
        for pattern in Self.vmReferences where pattern[1] != "vms" && pattern[1] != "routes" {
            found += config.paths(pattern).filter { config.value(at: $0)?.string == name }.map(Self.display)
        }
        found += config.paths(["spec", "ports", .any]).filter {
            TopologyPort(config.value(at: $0)?.string ?? "", scoped: false)?.vm == name
        }.map(Self.display)
        found += config.paths(["spec", "ingress", "routes", .any, "to"]).filter {
            config.value(at: $0)?.string?.hasPrefix(name + ":") == true && name != "oidc"
        }.map(Self.display)
        return found
    }

    private static func display(_ path: YAMLPath) -> String {
        path.dropFirst().map { step in
            switch step {
            case .key(let key): key
            case .index(let index): String(index + 1)
            }
        }.joined(separator: ".")
    }

    // MARK: Deleting

    /// VMs a deletion takes along because they lose their last network.
    func vmsLost(deleting elements: [TopologyElement]) -> [String] {
        let lost = Set(elements.compactMap { if case let .network(name) = $0 { name } else { nil } })
        return vms.filter { vm in
            !elements.contains(.vm(vm.name)) && !vm.nics.isEmpty && vm.nics.allSatisfy { lost.contains($0.network) }
        }.map(\.name)
    }

    mutating func delete(_ elements: [TopologyElement]) throws {
        let networks = Set(elements.compactMap { if case let .network(name) = $0 { name } else { nil } })
        let vmNames = Set(elements.compactMap { if case let .vm(name) = $0 { name } else { nil } } + vmsLost(deleting: elements))
        let routeNames = Set(elements.compactMap { if case let .route(name) = $0 { name } else { nil } })
        let policyNames = Set(elements.compactMap { if case let .policy(name) = $0 { name } else { nil } })
        let staleRoutes = Set(routes.filter { networks.contains($0.from) || networks.contains($0.to) || vmNames.contains($0.via) }.map(\.name))
            .union(routeNames)
        let remaining = vms.filter { !vmNames.contains($0.name) }
        try edit { editor in
            for name in networks { try editor.remove(["spec", "networks", .key(name)]) }
            for name in vmNames { try editor.remove(["spec", "vms", .key(name)]) }
            for vm in remaining {
                let path: YAMLPath = ["spec", "vms", .key(vm.name)]
                try editor.removeItems(path + ["networks"]) { networks.contains($0["name"]?.string ?? "") }
                try editor.removeItems(path + ["dependsOn"]) { vmNames.contains($0.string ?? "") }
            }
            try editor.removeItems(["spec", "routes"]) { staleRoutes.contains($0["name"]?.string ?? "") }
            try editor.removeItems(["spec", "policies"]) {
                networks.contains($0["network"]?.string ?? "") || policyNames.contains($0["name"]?.string ?? "")
            }
            try editor.layout.remove { key in
                for prefix in ["net:", "igw:", "uplink:"] where key.hasPrefix(prefix) { return networks.contains(String(key.dropFirst(prefix.count))) }
                if key.hasPrefix("vm:") { return vmNames.contains(String(key.dropFirst(3))) }
                if key.hasPrefix("route:") { return staleRoutes.contains(String(key.dropFirst(6))) }
                let parts = key.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                return parts.count == 3 && parts[0] == "attach" && (vmNames.contains(parts[1]) || networks.contains(parts[2]))
            }
        }
    }

    // MARK: Interfaces

    mutating func attach(_ name: String, to target: String, ip: String? = nil) throws {
        let vm = try requireVM(name)
        guard network(target) != nil else { throw Self.networkMissing(target) }
        guard vm.ip(on: target) == nil else { throw Self.attachmentExists }
        let nic = NIC(network: target, ip: try ip ?? nextIP(on: target))
        try edit { try $0.append(["spec", "vms", .key(name), "networks"], nic.value) }
    }

    mutating func reassign(_ name: String, from source: String, to target: String) throws {
        guard source != target else { return }
        let vm = try requireVM(name)
        guard network(target) != nil else { throw Self.networkMissing(target) }
        guard vm.ip(on: target) == nil else { throw Self.attachmentExists }
        guard let index = vm.nics.firstIndex(where: { $0.network == source }) else {
            throw NativeMessage("Interface \(source) fehlt", "Interface \(source) missing")
        }
        let ip = try nextIP(on: target)
        let path: YAMLPath = ["spec", "vms", .key(name), "networks", .index(index)]
        try edit { editor in
            try editor.set(path + ["name"], .string(target))
            try editor.set(path + ["ip"], .string(ip))
            try editor.dropRoutes(via: name, network: source)
            try editor.layout.rename { $0 == "attach:\(name):\(source)" ? "attach:\(name):\(target)" : nil }
        }
    }

    mutating func detach(_ name: String, from source: String) throws {
        let vm = try requireVM(name)
        guard vm.nics.count > 1 else {
            throw NativeMessage("Letztes Interface kann nicht entfernt werden", "Cannot remove last interface")
        }
        try edit { editor in
            try editor.removeItems(["spec", "vms", .key(name), "networks"]) { $0["name"]?.string == source }
            try editor.dropRoutes(via: name, network: source)
            try editor.layout.remove { $0 == "attach:\(name):\(source)" || vm.nics.count == 2 && $0.hasPrefix("attach:\(name):") }
        }
    }

    /// Already attached: becomes the first interface. One other network: moves. Otherwise: joins as the first interface.
    mutating func assignPrimary(_ name: String, to target: String) throws {
        let vm = try requireVM(name)
        guard network(target) != nil else { throw Self.networkMissing(target) }
        guard vm.nics.first?.network != target else { return }
        let path: YAMLPath = ["spec", "vms", .key(name), "networks"]
        if let index = vm.nics.firstIndex(where: { $0.network == target }) {
            let order = [index] + vm.nics.indices.filter { $0 != index }
            try edit { $0.config = try $0.config.applying(.reorder(path, order)) }
        } else if vm.nics.count == 1 {
            try reassign(name, from: vm.nics[0].network, to: target)
        } else {
            let nic = NIC(network: target, ip: try nextIP(on: target))
            try edit { $0.config = try $0.config.applying(.insert(path, index: 0, nic.value)) }
        }
    }

    mutating func updateIP(_ name: String, on target: String, ip: String) throws {
        let vm = try requireVM(name)
        guard let index = vm.nics.firstIndex(where: { $0.network == target }) else {
            throw NativeMessage("NIC \(target) fehlt", "NIC \(target) missing")
        }
        try edit { try $0.set(["spec", "vms", .key(name), "networks", .index(index), "ip"], .string(ip)) }
    }

    // MARK: Routes and policies

    /// Adds the route or replaces the one called `old`.
    mutating func setRoute(_ route: Route, replacing old: String? = nil) throws {
        let name = try Self.checkedName(route.name)
        let current = old ?? name
        if name != current, self.route(name) != nil { throw NativeMessage("Route \(name) existiert bereits", "Route \(name) already exists") }
        try edit { editor in
            let fields: [YAMLValue.Field] = [.init("name", .string(name)), .init("from", .string(route.from)),
                                             .init("to", .string(route.to)), .init("via", .string(route.via))]
            if let index = editor.index(["spec", "routes"], name: current) {
                for field in fields { try editor.set(["spec", "routes", .index(index), .key(field.key)], field.value) }
            } else { try editor.append(["spec", "routes"], .mapping(fields)) }
            if name != current { try editor.layout.rename { $0 == "route:" + current ? "route:" + name : nil } }
        }
    }

    /// Returns the policy that holds a network's rules, creating it if needed.
    @discardableResult
    mutating func ensurePolicy(for network: String) throws -> String {
        if let existing = policies(of: network).first { return existing.name }
        let name = Self.unique(network + "-default", policies.map(\.name))
        try setPolicy(Policy(name: name, network: network))
        return name
    }

    /// Adds the policy or replaces the one called `old`.
    mutating func setPolicy(_ policy: Policy, replacing old: String? = nil) throws {
        let name = try Self.checkedName(policy.name)
        let current = old ?? name
        if name != current, self.policy(name) != nil { throw NativeMessage("Policy \(name) existiert bereits", "Policy \(name) already exists") }
        let previous = self.policy(current)
        try edit { editor in
            guard let previous, let index = editor.index(["spec", "policies"], name: current) else {
                var fields: [YAMLValue.Field] = [.init("name", .string(name)), .init("network", .string(policy.network))]
                if let via = policy.via { fields.append(.init("via", .string(via))) }
                fields += [.init("forward", .string("deny-all")), .init("allow", .sequence(policy.allow.map(\.value)))]
                return try editor.append(["spec", "policies"], .mapping(fields))
            }
            let path: YAMLPath = ["spec", "policies", .index(index)]
            try editor.set(path + ["name"], .string(name))
            try editor.set(path + ["network"], .string(policy.network))
            if previous.via != policy.via {
                if let via = policy.via { try editor.set(path + ["via"], .string(via)) } else { try editor.remove(path + ["via"]) }
            }
            if previous.allow != policy.allow { try editor.setAllow(path, previous.allow, policy.allow) }
        }
    }

    mutating func setAllow(_ name: String, _ rules: [AllowRule]) throws {
        guard var policy = policy(name) else { throw NativeMessage("Policy \(name) fehlt", "Policy \(name) missing") }
        policy.allow = rules
        try setPolicy(policy)
    }

    // MARK: Helpers

    private func requireVM(_ name: String) throws -> VM {
        guard let vm = vm(name) else { throw Self.vmMissing(name) }
        return vm
    }

    private static func checkedName(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard isValidName(name) else {
            throw NativeMessage("Name: 1–63 Zeichen, startet alphanumerisch ([A-Za-z0-9._-])",
                                "Name: 1–63 chars, starts alphanumeric ([A-Za-z0-9._-])")
        }
        return name
    }

    private static func networkMissing(_ name: String) -> NativeMessage { NativeMessage("Netz \(name) fehlt", "Network \(name) missing") }
    private static func vmMissing(_ name: String) -> NativeMessage { NativeMessage("VM \(name) fehlt", "VM \(name) missing") }
    private static var attachmentExists: NativeMessage { NativeMessage("Attachment existiert bereits", "Attachment already exists") }
}

private extension TopologyDocument.NIC {
    var value: YAMLValue { .mapping([.init("name", .string(network)), .init("ip", .string(ip))]) }
}

private extension TopologyDocument.AllowRule {
    var value: YAMLValue {
        .mapping([.init("to", .string(to)), .init("proto", .string(proto)), .init("ports", .sequence(ports.map(YAMLValue.int)))])
    }
}

enum YAMLPattern: Equatable, ExpressibleByStringLiteral {
    case key(String), any
    init(stringLiteral value: String) { self = .key(value) }
}

extension YAMLDocument {
    /// Existing paths that match a pattern. `.any` covers all keys and indices.
    func paths(_ pattern: [YAMLPattern]) -> [YAMLPath] {
        pattern.reduce([[]]) { paths, step in
            paths.flatMap { path -> [YAMLPath] in
                guard let value = value(at: path) else { return [] }
                switch step {
                case .key(let key): return value[key] == nil ? [] : [path + [.key(key)]]
                case .any:
                    if let fields = value.fields { return fields.map { path + [.key($0.key)] } }
                    return (value.items ?? []).indices.map { path + [.index($0)] }
                }
            }
        }
    }
}

private extension TopologyDocument.Editor {
    mutating func rewrite(_ pattern: [YAMLPattern], _ transform: (String) -> String?) throws {
        for path in config.paths(pattern) {
            guard let text = config.value(at: path)?.string, let next = transform(text) else { continue }
            try set(path, .string(next))
        }
    }

    mutating func replace(_ pattern: [YAMLPattern], _ old: String, _ new: String) throws {
        try rewrite(pattern) { $0 == old ? new : nil }
    }

    mutating func dropRoutes(via vm: String, network: String) throws {
        let names = (config.value(at: ["spec", "routes"])?.items ?? []).filter {
            $0["via"]?.string == vm && ($0["from"]?.string == network || $0["to"]?.string == network)
        }.compactMap { $0["name"]?.string }
        try removeItems(["spec", "routes"]) { names.contains($0["name"]?.string ?? "") }
        try layout.remove { key in names.contains { key == "route:" + $0 } }
    }

    /// Keeps the written form of rules that did not change, e.g. omitted ports.
    mutating func setAllow(_ path: YAMLPath, _ old: [TopologyDocument.AllowRule], _ new: [TopologyDocument.AllowRule]) throws {
        let written = config.value(at: path + ["allow"])?.items ?? []
        var free = Array(old.indices)
        let values = new.map { rule -> YAMLValue in
            guard let match = free.firstIndex(where: { old[$0] == rule }) else { return rule.value }
            return written[free.remove(at: match)]
        }
        try set(path + ["allow"], .sequence(values))
    }
}

/// IPv4 network arithmetic.
struct TopologyCIDR: CustomStringConvertible, Equatable {
    let network, mask: UInt32
    let prefix: Int

    init?(_ text: String) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let address = Self.address(String(parts[0])), let prefix = Int(parts[1]), (0...32).contains(prefix) else { return nil }
        self.prefix = prefix
        mask = prefix == 0 ? 0 : UInt32.max << UInt32(32 - prefix)
        network = address & mask
    }

    static func address(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        return parts.reduce(UInt32(0) as UInt32?) { result, part in
            guard let result, !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCII), let byte = UInt8(part) else { return nil }
            return result << 8 | UInt32(byte)
        }
    }

    func offset(_ ip: String) -> UInt32? { Self.address(ip).map { $0 &- network } }
    func contains(_ ip: String) -> Bool { Self.address(ip).map { $0 & mask == network } ?? false }
    func overlaps(_ other: TopologyCIDR) -> Bool { network & other.mask == other.network || other.network & mask == network }

    func address(_ host: Int) -> String {
        let value = network &+ UInt32(host)
        return [24, 16, 8, 0].map { String(value >> UInt32($0) & 255) }.joined(separator: ".")
    }

    /// Network and broadcast address, .1, and the Mac's two addresses at the end
    /// (gateway/DNS .254 and ingress .253 in a /24).
    func isReserved(_ ip: String) -> Bool {
        guard let address = Self.address(ip) else { return false }
        return address &- network <= 1 || (network | ~mask) &- address <= 2
    }

    var description: String { address(0) + "/" + String(prefix) }
}
