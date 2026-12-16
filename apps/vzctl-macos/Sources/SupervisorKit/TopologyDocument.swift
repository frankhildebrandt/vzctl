import Foundation

public enum TopologyElement: Hashable, Sendable, Identifiable {
    case internet, network(String), vm(String), route(String), policy(String)

    public var id: String {
        switch self {
        case .internet: "internet"
        case .network(let name): "net:" + name
        case .vm(let name): "vm:" + name
        case .route(let name): "route:" + name
        case .policy(let name): "policy:" + name
        }
    }

    public var name: String {
        switch self {
        case .internet: "internet"
        case .network(let name), .vm(let name), .route(let name), .policy(let name): name
        }
    }
}

/// The topology part of hypernetwork.config.yaml together with its source.
/// Every mutation edits that source, so everything else keeps its bytes.
public struct TopologyDocument: Sendable, Equatable {
    public struct Network: Equatable, Sendable, Identifiable {
        public var name, cidr: String
        public var mode = "shared"
        public var dhcp = false
        public var natEgress = true
        public var backend = "vmnet"
        public var id: String { name }
        public var isDocker: Bool { backend == "docker" }
    }

    public struct NIC: Equatable, Hashable, Sendable, Identifiable {
        public var network, ip: String
        public var id: String { network }
        public init(network: String, ip: String) { self.network = network; self.ip = ip }
    }

    public struct VM: Equatable, Sendable, Identifiable {
        public var name, from, disk: String
        public var cpus: Int?
        public var memory: String?
        public var graphics: Bool = false
        public var nics: [NIC]
        public var roles: [String] = []
        public var dependsOn: [String] = []
        public var ports: [String] = []
        public var containers: [Container] = []
        public var composeFiles: [ComposeFile] = []
        public var id: String { name }
        public var isRouter: Bool { roles.contains("router") }
        public var isDocker: Bool { roles.contains("docker") }
        public var hasWorkloads: Bool { !containers.isEmpty || !composeFiles.isEmpty }
        public func ip(on network: String) -> String? { nics.first { $0.network == network }?.ip }
    }

    public struct Route: Equatable, Sendable, Identifiable {
        public var name, from, to, via: String
        public var id: String { name }
        public init(name: String, from: String, to: String, via: String) {
            self.name = name; self.from = from; self.to = to; self.via = via
        }
    }

    public struct AllowRule: Equatable, Hashable, Sendable {
        public var to, proto: String
        public var ports: [Int]
        public init(to: String, proto: String, ports: [Int] = []) { self.to = to; self.proto = proto; self.ports = ports }

        /// "TCP 80, 443" or "ICMP".
        public var summary: String {
            ([proto.uppercased()] + (ports.isEmpty ? [] : [ports.map(String.init).joined(separator: ", ")])).joined(separator: " ")
        }
    }

    public struct Policy: Equatable, Sendable, Identifiable {
        public var name, network: String
        public var via: String?
        public var allow: [AllowRule] = []
        public var id: String { name }
    }

    /// A way into the environment from this Mac: an ingress host or a forwarded port.
    public struct Entrance: Equatable, Sendable, Identifiable {
        public enum Kind: Sendable { case ingress, port }
        public let kind: Kind
        public let label: String
        public let vm: String?
        public let port: String
        public var id: String { label + ">" + (vm ?? "") + ":" + port }
    }

    public private(set) var networks: [Network] = []
    public private(set) var vms: [VM] = []
    public private(set) var routes: [Route] = []
    public private(set) var policies: [Policy] = []
    public private(set) var entrances: [Entrance] = []
    public private(set) var images: [String] = []
    public private(set) var project = ""
    public private(set) var layout: TopologyLayout

    private(set) var config: YAMLDocument

    public var yaml: String { config.source }
    public var diagram: String? { layout.text }

    public static func == (left: Self, right: Self) -> Bool {
        left.yaml.utf8.elementsEqual(right.yaml.utf8) && left.layout == right.layout
    }

    public init(yaml: String, diagram: String?) throws {
        do { config = try YAMLDocument(yaml) } catch { throw Self.invalid(Self.describe(error)) }
        layout = try TopologyLayout(diagram)
        try decode()
    }

    // MARK: Lookup

    public func network(_ name: String) -> Network? { networks.first { $0.name == name } }
    public func vm(_ name: String) -> VM? { vms.first { $0.name == name } }
    public func route(_ name: String) -> Route? { routes.first { $0.name == name } }
    public func policy(_ name: String) -> Policy? { policies.first { $0.name == name } }
    public func policies(of network: String) -> [Policy] { policies.filter { $0.network == network } }
    public func vms(on network: String) -> [VM] { vms.filter { $0.ip(on: network) != nil } }

    public func contains(_ element: TopologyElement) -> Bool {
        switch element {
        case .internet: true
        case .network(let name): network(name) != nil
        case .vm(let name): vm(name) != nil
        case .route(let name): route(name) != nil
        case .policy(let name): policy(name) != nil
        }
    }

    public var elements: [TopologyElement] {
        networks.map { .network($0.name) } + vms.map { .vm($0.name) } + routes.map { .route($0.name) } + policies.map { .policy($0.name) }
    }

    // MARK: Editing

    /// Applies a change as a unit: either all edits can be written safely, or none.
    mutating func edit(_ change: (inout Editor) throws -> Void) throws {
        var editor = Editor(config: config, layout: layout)
        do {
            try change(&editor)
            var next = self
            next.config = editor.config
            next.layout = editor.layout
            try next.decode()
            self = next
        } catch let error as YAMLDocumentError {
            throw Self.refused(error)
        }
    }

    struct Editor {
        var config: YAMLDocument
        var layout: TopologyLayout

        mutating func set(_ path: YAMLPath, _ value: YAMLValue) throws { config = try config.setting(path, value) }
        mutating func remove(_ path: YAMLPath) throws { config = try config.removing(path) }
        mutating func rename(_ path: YAMLPath, to key: String) throws { config = try config.applying(.rename(path, to: key)) }
        mutating func append(_ path: YAMLPath, _ value: YAMLValue) throws {
            config = try config.applying(.insert(path, index: config.value(at: path)?.items?.count ?? 0, value))
        }

        mutating func removeItems(_ path: YAMLPath, where matches: (YAMLValue) -> Bool) throws {
            for (index, item) in (config.value(at: path)?.items ?? []).enumerated().reversed() where matches(item) {
                try remove(path + [.index(index)])
            }
        }

        func index(_ path: YAMLPath, name: String) -> Int? {
            config.value(at: path)?.items?.firstIndex { $0["name"]?.string == name }
        }
    }

    private static func refused(_ error: YAMLDocumentError) -> NativeMessage {
        NativeMessage("Diese Änderung lässt sich nicht verlustfrei in hypernetwork.config.yaml schreiben. Bitte die Datei im Texteditor anpassen. (\(describe(error)))",
                      "This change cannot be written to hypernetwork.config.yaml without loss. Please edit the file in a text editor. (\(describe(error)))")
    }

    // MARK: Decoding

    static func invalid(_ details: String) -> NativeMessage {
        NativeMessage("Ungültige hypernetwork.config.yaml: \(details)", "Invalid hypernetwork.config.yaml: \(details)")
    }

    private static func describe(_ error: any Error) -> String {
        guard let error = error as? YAMLDocumentError else { return String(describing: error) }
        return switch error {
        case .syntax(let line): "YAML:\(line)"
        case .multipleDocuments: "YAML: ---"
        case .unsupportedKey: "YAML: key"
        case .duplicateKey(let key): "YAML: duplicate key \(key)"
        case .unsafeEdit(let reason): reason
        }
    }

    private mutating func decode() throws {
        let root = config.value
        guard root["apiVersion"]?.string == "hypernetwork/v1" else { throw Self.invalid("apiVersion") }
        guard root["kind"]?.string == "Environment" else { throw Self.invalid("kind") }
        guard let spec = root["spec"], spec.fields != nil else { throw Self.invalid("spec") }
        let reader = Reader()
        project = try reader.text(spec, "project", "spec")
        images = try reader.map(spec, "images").map(\.key)
        networks = try reader.map(spec, "networks").map { field in
            let path = "spec.networks." + field.key
            return Network(name: field.key, cidr: try reader.text(field.value, "cidr", path),
                           mode: try reader.choice(field.value, "mode", ["shared", "host"], "shared", path),
                           dhcp: try reader.flag(field.value, "dhcp", false, path),
                           natEgress: try reader.flag(field.value, "natEgress", true, path),
                           backend: try reader.choice(field.value, "backend", ["vmnet", "docker"], "vmnet", path))
        }
        vms = try reader.map(spec, "vms").map { field in
            let path = "spec.vms." + field.key
            if field.value["disk"] != nil, field.value["dataDisk"] != nil {
                let prefix = path + ".disk: "
                throw NativeMessage("Ungültige hypernetwork.config.yaml: \(prefix)nur eines der Felder disk und dataDisk angeben",
                                    "Invalid hypernetwork.config.yaml: \(prefix)use only one VM disk field, disk or dataDisk")
            }
            let nics = try reader.list(field.value, "networks", path).enumerated().map { index, nic in
                NIC(network: try reader.text(nic, "name", "\(path).networks.\(index)"),
                    ip: try reader.text(nic, "ip", "\(path).networks.\(index)"))
            }
            let workloads = try Self.decodeWorkloads(field.value, path)
            return VM(name: field.key, from: try reader.text(field.value, "from", path),
                      disk: try reader.text(field.value, field.value["dataDisk"] == nil ? "disk" : "dataDisk", path),
                      cpus: try reader.number(field.value, "cpus", path), memory: try reader.size(field.value, "memory", path),
                      graphics: try reader.flag(field.value, "graphics", false, path),
                      nics: nics, roles: try reader.strings(field.value, "roles", path),
                      dependsOn: try reader.strings(field.value, "dependsOn", path),
                      ports: try reader.strings(field.value, "ports", path),
                      containers: workloads.containers, composeFiles: workloads.compose)
        }
        routes = try reader.list(spec, "routes", "spec").enumerated().map { index, item in
            let path = "spec.routes.\(index)"
            return Route(name: try reader.text(item, "name", path), from: try reader.text(item, "from", path),
                         to: try reader.text(item, "to", path), via: try reader.text(item, "via", path))
        }
        policies = try reader.list(spec, "policies", "spec").enumerated().map { index, item in
            let path = "spec.policies.\(index)"
            _ = try reader.choice(item, "forward", ["deny-all"], nil, path)
            return Policy(name: try reader.text(item, "name", path), network: try reader.text(item, "network", path),
                          via: item["via"] == nil || item["via"] == .null ? nil : try reader.text(item, "via", path),
                          allow: try reader.list(item, "allow", path).enumerated().map { index, rule in
                let path = "\(path).allow.\(index)"
                return AllowRule(to: try reader.text(rule, "to", path),
                                 proto: try reader.choice(rule, "proto", ["tcp", "udp", "icmp"], nil, path),
                                 ports: try reader.list(rule, "ports", path).map {
                    guard let port = $0.int, (1...65535).contains(port) else { throw Self.invalid(path + ".ports") }
                    return port
                })
            })
        }
        for (kind, names) in [("routes", routes.map(\.name)), ("policies", policies.map(\.name))] where Set(names).count != names.count {
            throw Self.invalid("spec.\(kind): name")
        }
        entrances = decodeEntrances(spec)
    }

    private func decodeEntrances(_ spec: YAMLValue) -> [Entrance] {
        var result: [Entrance] = []
        if spec["ingress"]?["enabled"]?.bool != false {
            for route in spec["ingress"]?["routes"]?.items ?? [] {
                guard let host = route["host"]?.string, let target = route["to"]?.string else { continue }
                let parts = target.split(separator: ":", maxSplits: 1).map(String.init)
                let vm = parts.first.flatMap { name in vms.contains { $0.name == name } ? name : nil }
                result.append(Entrance(kind: .ingress, label: host, vm: vm, port: vm == nil ? target : parts.dropFirst().first ?? ""))
            }
        }
        for value in spec["ports"]?.items ?? [] {
            guard let text = value.string else { continue }
            let forward = TopologyPort(text, scoped: false)
            result.append(Entrance(kind: .port, label: ":" + (forward?.host ?? text), vm: forward?.vm, port: forward?.guest ?? ""))
        }
        for vm in vms {
            for text in vm.ports {
                let forward = TopologyPort(text, scoped: true)
                result.append(Entrance(kind: .port, label: ":" + (forward?.host ?? text), vm: vm.name, port: forward?.guest ?? ""))
            }
        }
        var seen: Set<String> = []
        return result.filter { seen.insert($0.id).inserted }
    }

    private struct Reader {
        func fail(_ path: String, _ key: String) -> NativeMessage { TopologyDocument.invalid(path + "." + key) }

        func map(_ value: YAMLValue, _ key: String) throws -> [YAMLValue.Field] {
            guard let child = value[key], child != .null else { return [] }
            guard let fields = child.fields else { throw fail("spec", key) }
            return fields
        }
        func list(_ value: YAMLValue, _ key: String, _ path: String) throws -> [YAMLValue] {
            guard let child = value[key], child != .null else { return [] }
            guard let items = child.items else { throw fail(path, key) }
            return items
        }
        func strings(_ value: YAMLValue, _ key: String, _ path: String) throws -> [String] {
            try list(value, key, path).map {
                guard let text = $0.string else { throw fail(path, key) }
                return text
            }
        }
        func text(_ value: YAMLValue, _ key: String, _ path: String) throws -> String {
            guard let text = value[key]?.string, !text.isEmpty else { throw fail(path, key) }
            return text
        }
        func flag(_ value: YAMLValue, _ key: String, _ fallback: Bool, _ path: String) throws -> Bool {
            guard let child = value[key] else { return fallback }
            guard let flag = child.bool else { throw fail(path, key) }
            return flag
        }
        func number(_ value: YAMLValue, _ key: String, _ path: String) throws -> Int? {
            guard let child = value[key], child != .null else { return nil }
            guard let number = child.int, number > 0 else { throw fail(path, key) }
            return number
        }
        /// Bare numbers are read, but always written back as text.
        func size(_ value: YAMLValue, _ key: String, _ path: String) throws -> String? {
            switch value[key] {
            case nil, .null: return nil
            case let .string(text): return text
            case let .int(number): return String(number)
            default: throw fail(path, key)
            }
        }
        func choice(_ value: YAMLValue, _ key: String, _ allowed: [String], _ fallback: String?, _ path: String) throws -> String {
            if value[key] == nil, let fallback { return fallback }
            guard let text = value[key]?.string, allowed.contains(text) else { throw fail(path, key) }
            return text
        }
    }
}

/// `host:guest`, `bind:host:guest`, `host:vm:guest` or `bind:host:vm:guest`.
struct TopologyPort {
    let host, guest: String
    let vm: String?
    private let vmIndex: Int?

    init?(_ text: String, scoped: Bool) {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let bound = parts.first.map { Int($0) == nil } ?? false
        let rest = bound ? Array(parts.dropFirst()) : parts
        guard rest.count == 2 || rest.count == 3 && !scoped else { return nil }
        host = rest[0]
        guest = rest[rest.count - 1]
        vm = rest.count == 3 ? rest[1] : nil
        vmIndex = rest.count == 3 ? (bound ? 2 : 1) : nil
    }

    func renaming(_ text: String, to name: String) -> String {
        guard let vmIndex else { return text }
        var parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        parts[vmIndex] = name
        return parts.joined(separator: ":")
    }
}

/// `.vzctl/diagram.json`. The map is arranged automatically; stored positions
/// belong to the Tauri editor and only follow renames and deletions.
public struct TopologyLayout: Sendable, Equatable {
    public private(set) var text: String?
    private var object: [String: Set<String>] = [:]

    init(_ text: String?) throws {
        self.text = text
        guard let text else { return }
        guard let keys = Self.read(text) else {
            throw NativeMessage(".vzctl/diagram.json ist beschädigt oder hat eine unbekannte Version.",
                                ".vzctl/diagram.json is damaged or has an unknown version.")
        }
        object = keys
    }

    public static func == (left: Self, right: Self) -> Bool {
        switch (left.text, right.text) {
        case (nil, nil): true
        case let (left?, right?): left.utf8.elementsEqual(right.utf8)
        default: false
        }
    }

    private static func read(_ text: String) -> [String: Set<String>]? {
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              json["schemaVersion"] as? Int == 1 else { return nil }
        var result: [String: Set<String>] = [:]
        for section in ["nodes", "edges"] {
            guard let value = json[section] else { continue }
            guard let entries = value as? [String: Any], entries.values.allSatisfy({ $0 is [String: Any] }) else { return nil }
            result[section] = Set(entries.keys)
        }
        return result
    }

    mutating func rename(_ transform: (String) -> String?) throws {
        for section in ["nodes", "edges"] {
            for key in (object[section] ?? []).sorted() {
                guard let next = transform(key), next != key else { continue }
                try edit(section, remove: object[section]?.contains(next) == true ? next : nil, rename: (key, next))
            }
        }
    }

    mutating func remove(where matches: (String) -> Bool) throws {
        for section in ["nodes", "edges"] {
            for key in (object[section] ?? []).sorted() where matches(key) { try edit(section, remove: key, rename: nil) }
        }
    }

    private mutating func edit(_ section: String, remove: String?, rename: (String, String)?) throws {
        guard let text else { return }
        let next = Self.splice(text, section, remove, rename) ?? Self.rewrite(text, section, remove, rename)
        guard let next, let keys = Self.read(next) else {
            throw NativeMessage(".vzctl/diagram.json konnte nicht angepasst werden.", "Could not update .vzctl/diagram.json.")
        }
        self.text = next
        object = keys
    }

    private static func splice(_ text: String, _ section: String, _ remove: String?, _ rename: (String, String)?) -> String? {
        guard var document = try? YAMLDocument(text) else { return nil }
        do {
            if let remove { document = try document.applying(.remove([.key(section), .key(remove)])) }
            if let rename { document = try document.applying(.rename([.key(section), .key(rename.0)], to: rename.1)) }
        } catch { return nil }
        let expected = rewrite(text, section, remove, rename).flatMap { parse($0) }
        guard let expected, parse(document.source)?.isEqual(expected) == true else { return nil }
        return document.source
    }

    private static func parse(_ text: String) -> NSDictionary? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? NSDictionary
    }

    /// Equivalent JSON, used when the text form is not valid YAML, e.g. with tabs.
    private static func rewrite(_ text: String, _ section: String, _ remove: String?, _ rename: (String, String)?) -> String? {
        guard var root = parse(text) as? [String: Any], var entries = root[section] as? [String: Any] else { return nil }
        if let remove { entries[remove] = nil }
        if let rename { entries[rename.1] = entries.removeValue(forKey: rename.0) }
        root[section] = entries
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(decoding: data, as: UTF8.self) + "\n"
    }
}
