import Foundation

public struct TopologyIssue: Equatable, Sendable, Identifiable {
    public enum Severity: Int, Sendable, Comparable {
        case error, warning, info
        public static func < (left: Self, right: Self) -> Bool { left.rawValue < right.rawValue }
    }
    public let id: String
    public let severity: Severity
    public let code: String
    public let message: NativeMessage
    public let element: TopologyElement?
}

public extension TopologyDocument {
    /// Local checks, with the same rules and texts as the previous editor.
    func validate() -> [TopologyIssue] {
        var issues: [TopologyIssue] = []
        func add(_ code: String, _ severity: TopologyIssue.Severity = .error, _ element: TopologyElement?, _ key: String,
                 _ german: String, _ english: String) {
            issues.append(.init(id: code + ":" + key, severity: severity, code: code,
                                message: NativeMessage(german, english), element: element))
        }
        if project == DefaultDocker.project {
            add("PROJECT_RESERVED", .error, nil, project,
                "Projektname \(project) ist für die Default-Docker-VM reserviert",
                "Project name \(project) is reserved for the default Docker VM")
        }
        validateNetworks(add)
        validateVMs(add)
        validateRoutes(add)
        validatePolicies(add)
        validateWorkloads(add)
        for network in networks {
            let members = vms(on: network.name)
            let name = network.name
            if members.isEmpty {
                add("NETWORK_EMPTY", .info, .network(name), name, "Netz \(name) hat keine VMs", "Network \(name) has no VMs")
            } else if network.dhcp {
                add("DHCP_WITH_STATIC", .error, .network(name), name, "Netz \(name): DHCP und statische IPs unzulässig",
                    "Network \(name): DHCP and static IPs not allowed")
            }
        }
        return issues
    }

    typealias Add = (String, TopologyIssue.Severity, TopologyElement?, String, String, String) -> Void

    private func validateNetworks(_ add: Add) {
        for (index, network) in networks.enumerated() {
            let name = network.name
            guard let cidr = TopologyCIDR(network.cidr) else {
                add("CIDR_INVALID", .error, .network(name), name, "Netz \(name): ungültiges CIDR \(network.cidr)",
                    "Network \(name): invalid CIDR \(network.cidr)")
                continue
            }
            if cidr.description != network.cidr || cidr.prefix < 8 || (!network.isDocker && cidr.prefix > 29) {
                let hint = network.isDocker ? "/8–/32" : "/8–/29"
                add("CIDR_INVALID", .error, .network(name), name,
                    "Netz \(name) braucht eine Netzadresse mit Präfix \(hint).",
                    "Network \(name) requires a network address with prefix \(hint).")
            }
            for other in networks.dropFirst(index + 1) {
                guard let otherCIDR = TopologyCIDR(other.cidr), cidr.overlaps(otherCIDR) else { continue }
                add("CIDR_OVERLAP", .error, .network(name), name + "/" + other.name, "CIDR von \(name) und \(other.name) überlappen",
                    "CIDR of \(name) and \(other.name) overlap")
            }
        }
        for network in networks where network.isDocker {
            let name = network.name
            if network.dhcp {
                add("DOCKER_BACKEND_DHCP", .error, .network(name), name, "Netz \(name): backend docker darf kein DHCP haben",
                    "Network \(name): backend docker cannot have DHCP")
            }
            if network.natEgress {
                add("DOCKER_BACKEND_NAT", .error, .network(name), name, "Netz \(name): backend docker braucht natEgress: false",
                    "Network \(name): backend docker needs natEgress: false")
            }
            let count = vms(on: name).count
            if count != 1 {
                add("DOCKER_BACKEND_OWNER", .error, .network(name), name,
                    "Netz \(name): backend docker braucht genau eine Owner-VM (gefunden: \(count))",
                    "Network \(name): backend docker needs exactly one owner VM (found: \(count))")
            }
        }
    }

    private func validateVMs(_ add: Add) {
        var used: [NIC: String] = [:]
        for vm in vms {
            let name = vm.name
            let element = TopologyElement.vm(name)
            if vm.nics.isEmpty {
                add("VM_NO_NETWORK", .warning, element, name, "VM \(name) hat kein Netzwerk", "VM \(name) has no network")
            }
            let backends = vm.nics.compactMap { network($0.network) }
            if backends.contains(where: \.isDocker) {
                if backends.allSatisfy(\.isDocker) {
                    add("DOCKER_BACKEND_NEEDS_VMNET", .error, element, name,
                        "VM \(name): backend-docker-Netz braucht zusätzlich ein vmnet-Attachment",
                        "VM \(name): backend-docker network needs an additional vmnet attachment")
                }
                if !vm.roles.contains("docker") || !vm.isRouter {
                    add("DOCKER_BACKEND_ROLES", .error, element, name, "VM \(name): backend-docker-Netz braucht roles [docker, router]",
                        "VM \(name): backend-docker network needs roles [docker, router]")
                }
            }
            for nic in vm.nics {
                let key = name + "/" + nic.network
                guard let network = network(nic.network) else {
                    add("NIC_UNKNOWN_NETWORK", .error, element, key, "VM \(name): Netz \(nic.network) fehlt",
                        "VM \(name): network \(nic.network) missing")
                    continue
                }
                let cidr = TopologyCIDR(network.cidr)
                if cidr?.contains(nic.ip) != true {
                    add("IP_OUT_OF_CIDR", .error, element, key, "VM \(name): IP \(nic.ip) nicht in \(network.cidr)",
                        "VM \(name): IP \(nic.ip) not in \(network.cidr)")
                }
                if !network.isDocker, let offset = cidr?.offset(nic.ip), (3...9).contains(offset) {
                    add("IP_RESERVED", .error, element, key, "VM \(name) braucht einen Host-Offset von 2 oder mindestens 10.",
                        "VM \(name) requires host offset 2 or at least 10.")
                } else if cidr?.isReserved(nic.ip) == true {
                    add("IP_RESERVED", .error, element, key, "VM \(name): IP \(nic.ip) ist reserviert (.0/.1 oder Mac-Adresse am Netzende)",
                        "VM \(name): IP \(nic.ip) is reserved (.0/.1 or Mac address at the end of the network)")
                }
                if network.isDocker, let cidr, cidr.offset(nic.ip) != 2 {
                    add("DOCKER_BACKEND_BIP", .error, element, key, "VM \(name): backend-docker-Netz \(nic.network) braucht Router-IP .2",
                        "VM \(name): backend-docker network \(nic.network) needs router IP .2")
                }
                if let previous = used[nic] {
                    add("IP_DUPLICATE", .error, element, key, "Doppelte IP \(nic.ip) auf \(nic.network) (\(previous), \(name))",
                        "Duplicate IP \(nic.ip) on \(nic.network) (\(previous), \(name))")
                } else { used[nic] = name }
            }
            for role in vm.roles where role != "router" && role != "docker" {
                add("ROLE_INVALID", .error, element, name + "/" + role, "VM \(name): unbekannte Role \(role)", "VM \(name): unknown role \(role)")
            }
            for dependency in vm.dependsOn where self.vm(dependency) == nil {
                add("DEPENDS_UNKNOWN", .error, element, name + "/" + dependency, "VM \(name): dependsOn \(dependency) unbekannt",
                    "VM \(name): dependsOn \(dependency) unknown")
            }
        }
    }

    private func validateRoutes(_ add: Add) {
        for route in routes {
            let name = route.name
            let element = TopologyElement.route(name)
            if network(route.from) == nil {
                add("ROUTE_UNKNOWN_FROM", .error, element, name, "Route \(name): from \(route.from) unbekannt", "Route \(name): from \(route.from) unknown")
            }
            if network(route.to) == nil {
                add("ROUTE_UNKNOWN_TO", .error, element, name, "Route \(name): to \(route.to) unbekannt", "Route \(name): to \(route.to) unknown")
            }
            guard let via = vm(route.via) else {
                add("ROUTE_UNKNOWN_VIA", .error, element, name, "Route \(name): via \(route.via) unbekannt", "Route \(name): via \(route.via) unknown")
                continue
            }
            if !via.isRouter {
                add("ROUTE_VIA_NOT_ROUTER", .error, element, name, "Route \(name): via \(route.via) braucht roles: [router]",
                    "Route \(name): via \(route.via) needs roles: [router]")
            }
            if via.ip(on: route.from) == nil || via.ip(on: route.to) == nil {
                add("ROUTE_VIA_NOT_ATTACHED", .error, element, name, "Route \(name): Router muss an \(route.from) und \(route.to) hängen",
                    "Route \(name): router must attach to \(route.from) and \(route.to)")
            }
        }
    }

    private func validatePolicies(_ add: Add) {
        for policy in policies {
            let name = policy.name
            let element = TopologyElement.policy(name)
            guard let source = network(policy.network) else {
                add("POLICY_UNKNOWN_NETWORK", .error, element, name, "Policy \(name): Netz \(policy.network) fehlt",
                    "Policy \(name): network \(policy.network) missing")
                continue
            }
            if let via = policy.via {
                let router = vm(via)
                if router == nil || router?.isRouter == false || router?.ip(on: policy.network) == nil {
                    add("POLICY_VIA_INVALID", .error, element, name, "Policy \(name): via \(via) ist kein Router an \(policy.network)",
                        "Policy \(name): via \(via) is not a router on \(policy.network)")
                }
            } else if routers(for: policy).count > 1 {
                add("POLICY_VIA_REQUIRED", .error, element, name, "Policy \(name): mehrere Router passen — via auswählen",
                    "Policy \(name): several routers match — choose via")
            }
            for (index, rule) in policy.allow.enumerated() {
                let key = name + "/" + String(index)
                let number = index + 1
                if rule.to == "internet" {
                    let reachable = vms(on: source.name).contains { vm in
                        vm.isRouter && vm.nics.contains { network($0.network)?.natEgress == true }
                    }
                    if !reachable, !source.isDocker {
                        add("POLICY_INTERNET_NO_ROUTER", .error, element, key,
                            "Policy \(name): to:internet braucht Router an \(source.name) mit natEgress-Netz",
                            "Policy \(name): to:internet needs router on \(source.name) with natEgress network")
                    }
                } else if network(rule.to) == nil {
                    add("POLICY_UNKNOWN_TO", .error, element, key, "Policy \(name) Regel \(number): Zielnetz \(rule.to) fehlt",
                        "Policy \(name) rule \(number): target network \(rule.to) missing")
                }
                if rule.proto != "icmp", rule.ports.isEmpty {
                    add("POLICY_PORTS_REQUIRED", .error, element, key, "Policy \(name) Regel \(number): \(rule.proto) braucht Ports",
                        "Policy \(name) rule \(number): \(rule.proto) needs ports")
                }
                if rule.proto == "icmp", !rule.ports.isEmpty {
                    add("POLICY_ICMP_NO_PORTS", .error, element, key, "Policy \(name) Regel \(number): ICMP ohne Ports",
                        "Policy \(name) rule \(number): ICMP without ports")
                }
            }
        }
    }

    // MARK: Access

    /// Routers that would enforce a policy. Apply needs exactly one.
    func routers(for policy: Policy) -> [VM] {
        vms.filter { vm in
            guard vm.isRouter, vm.nics.count > 1, policy.via == nil || policy.via == vm.name, vm.ip(on: policy.network) != nil else { return false }
            let targets = policy.allow.map(\.to)
            guard targets.allSatisfy({ $0 == "internet" || vm.ip(on: $0) != nil }) else { return false }
            return !targets.contains("internet") || targets.contains { $0 != "internet" }
                || vm.nics.contains { network($0.network)?.natEgress == true }
        }
    }

    /// Routers attached to both ends; for the Internet, those with a NAT network.
    func routers(from source: String, to target: String) -> [VM] {
        vms(on: source).filter { vm in
            guard vm.isRouter else { return false }
            if target == "internet" {
                return vm.nics.contains { network($0.network)?.natEgress == true } || network(source)?.isDocker == true && vm.nics.count > 1
            }
            return vm.ip(on: target) != nil
        }
    }

    /// Who may reach whom, and why.
    func access(from source: String, to target: String) -> TopologyAccess {
        var rules: [TopologyAccess.Rule] = []
        for policy in policies(of: source) {
            for (index, rule) in policy.allow.enumerated() where rule.to == target {
                rules.append(.init(policy: policy.name, index: index, rule: rule, routers: routers(for: policy).map(\.name)))
            }
        }
        let candidates = routers(from: source, to: target).map(\.name)
        func result(_ state: TopologyAccess.State, _ german: String, _ english: String) -> TopologyAccess {
            .init(source: source, target: target, state: state, rules: rules, routers: candidates, reason: NativeMessage(german, english))
        }
        if source == target {
            return result(.direct, "Gleiches Netz — VMs erreichen sich direkt, ohne Router.", "Same network — VMs reach each other directly, without a router.")
        }
        if target == "internet", network(source)?.natEgress == true {
            return result(.direct, "NAT über diesen Mac — alle Protokolle.", "NAT through this Mac — all protocols.")
        }
        if rules.isEmpty {
            if candidates.isEmpty {
                return target == "internet"
                    ? result(.denied, "Isoliert: kein NAT und kein Router ins Internet.", "Isolated: no NAT and no router to the Internet.")
                    : result(.denied, "Kein Router verbindet \(source) mit \(target).", "No router connects \(source) and \(target).")
            }
            return result(.denied, "Keine Regel erlaubt das (deny-all).", "No rule allows this (deny-all).")
        }
        if rules.contains(where: { $0.routers.isEmpty }) {
            return result(.incomplete, "Kein passender Router — die Regel kann nicht angewendet werden.", "No matching router — the rule cannot be applied.")
        }
        if rules.contains(where: { $0.routers.count > 1 }) {
            return result(.incomplete, "Mehrere Router passen — bitte via auswählen.", "Several routers match — please choose via.")
        }
        let via = Set(rules.flatMap(\.routers)).sorted().joined(separator: ", ")
        return result(.allowed, "Erlaubt durch \(Set(rules.map(\.policy)).sorted().joined(separator: ", ")), via \(via).",
                      "Allowed by \(Set(rules.map(\.policy)).sorted().joined(separator: ", ")), via \(via).")
    }
}


public struct TopologyAccess: Equatable, Sendable {
    public enum State: Sendable { case direct, allowed, incomplete, denied }
    public struct Rule: Equatable, Sendable {
        public let policy: String
        public let index: Int
        public let rule: TopologyDocument.AllowRule
        public let routers: [String]
    }
    public let source, target: String
    public let state: State
    public let rules: [Rule]
    /// Routers that could connect both ends.
    public let routers: [String]
    public let reason: NativeMessage
}

// MARK: - History and changes

public struct TopologyHistory: Sendable {
    public private(set) var current: TopologyDocument
    private var past: [TopologyDocument] = []
    private var future: [TopologyDocument] = []
    private static let limit = 80

    public init(_ document: TopologyDocument) { current = document }

    public var canUndo: Bool { !past.isEmpty }
    public var canRedo: Bool { !future.isEmpty }

    /// All edits of one change succeed together; an unchanged document adds no step.
    public mutating func change(_ edit: (inout TopologyDocument) throws -> Void) throws {
        var next = current
        try edit(&next)
        guard next != current else { return }
        past = (past + [current]).suffix(Self.limit)
        future = []
        current = next
    }

    public mutating func undo() {
        guard let previous = past.popLast() else { return }
        future.append(current)
        current = previous
    }

    public mutating func redo() {
        guard let next = future.popLast() else { return }
        past.append(current)
        current = next
    }
}

public struct TopologyChange: Equatable, Sendable, Identifiable {
    public enum Kind: Sendable { case added, removed, changed }
    public let kind: Kind
    public let element: TopologyElement
    public let message: NativeMessage
    public var id: String { element.id + ":" + String(describing: kind) }
}

public extension TopologyDocument {
    /// What saving would change, in reading order.
    func changes(since old: TopologyDocument) -> [TopologyChange] {
        var result: [TopologyChange] = []
        func compare<Item: Equatable>(_ before: [Item], _ after: [Item], _ name: KeyPath<Item, String>, _ label: (String, String),
                                      _ element: (String) -> TopologyElement, _ detail: (Item) -> String, _ describe: (Item, Item) -> [String],
                                      _ stripped: (Item) -> Item) {
            var removed = before.filter { item in !after.contains { $0[keyPath: name] == item[keyPath: name] } }
            for item in after {
                let key = item[keyPath: name]
                if let previous = before.first(where: { $0[keyPath: name] == key }) {
                    let parts = describe(previous, item)
                    if previous != item {
                        let text = parts.isEmpty ? "" : ": " + parts.joined(separator: " · ")
                        result.append(.init(kind: .changed, element: element(key), message: NativeMessage("\(label.0) \(key)\(text)", "\(label.1) \(key)\(text)")))
                    }
                } else if let index = removed.firstIndex(where: { stripped($0) == stripped(item) }) {
                    let previous = removed.remove(at: index)[keyPath: name]
                    result.append(.init(kind: .changed, element: element(key), message: NativeMessage("\(label.0) \(previous) heißt jetzt \(key)", "\(label.1) \(previous) renamed to \(key)")))
                } else {
                    result.append(.init(kind: .added, element: element(key), message: NativeMessage("\(label.0) \(key) neu · \(detail(item))", "\(label.1) \(key) added · \(detail(item))")))
                }
            }
            for item in removed {
                let key = item[keyPath: name]
                result.append(.init(kind: .removed, element: element(key), message: NativeMessage("\(label.0) \(key) entfernt", "\(label.1) \(key) removed")))
            }
        }
        compare(old.networks, networks, \.name, ("Netz", "Network"), TopologyElement.network, { $0.cidr }, { a, b in
            [a.cidr == b.cidr ? nil : "\(a.cidr) → \(b.cidr)", a.mode == b.mode ? nil : "\(a.mode) → \(b.mode)",
             a.natEgress == b.natEgress ? nil : "NAT \(a.natEgress ? "on" : "off") → \(b.natEgress ? "on" : "off")",
             a.dhcp == b.dhcp ? nil : "DHCP \(b.dhcp ? "on" : "off")", a.backend == b.backend ? nil : "\(a.backend) → \(b.backend)"].compactMap { $0 }
        }, { var item = $0; item.name = ""; return item })
        compare(old.vms, vms, \.name, ("VM", "VM"), TopologyElement.vm, { $0.nics.map { $0.network + " " + $0.ip }.joined(separator: ", ") }, { a, b in
            [a.nics == b.nics ? nil : b.nics.map { $0.network + " " + $0.ip }.joined(separator: ", "),
             a.cpus == b.cpus ? nil : "\(b.cpus.map(String.init) ?? "–") vCPU", a.memory == b.memory ? nil : b.memory ?? "–",
             a.graphics == b.graphics ? nil : "graphics \(b.graphics ? "on" : "off")",
             a.disk == b.disk ? nil : "Disk \(b.disk)", a.roles == b.roles ? nil : "roles [\(b.roles.joined(separator: ", "))]",
             a.dependsOn == b.dependsOn ? nil : "dependsOn [\(b.dependsOn.joined(separator: ", "))]",
             a.containers == b.containers ? nil : "Container [\(b.containers.map(\.name).joined(separator: ", "))]",
             a.composeFiles == b.composeFiles ? nil : "Compose [\(b.composeFiles.map(\.file).joined(separator: ", "))]"].compactMap { $0 }
        }, { var item = $0; item.name = ""; return item })
        compare(old.routes, routes, \.name, ("Route", "Route"), TopologyElement.route, { "\($0.from) → \($0.to) via \($0.via)" },
                { _, b in ["\(b.from) → \(b.to) via \(b.via)"] }, { var item = $0; item.name = ""; return item })
        func rules(_ policy: Policy) -> String {
            policy.allow.isEmpty ? "deny-all" : policy.allow.map { "\(policy.network) → \($0.to) \($0.summary)" }.joined(separator: " · ")
        }
        compare(old.policies, policies, \.name, ("Policy", "Policy"), TopologyElement.policy, rules,
                { a, b in [rules(b)] + (a.via == b.via ? [] : ["via " + (b.via ?? "–")]) }, { var item = $0; item.name = ""; return item })
        return result
    }
}
