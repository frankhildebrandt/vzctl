import Foundation

/// Docker workloads of a VM: `vms.<vm>.containers` and `vms.<vm>.composeFiles`.
public extension TopologyDocument {
    struct KeyValue: Equatable, Hashable, Sendable {
        public var key, value: String
        public init(_ key: String, _ value: String) { self.key = key; self.value = value }
    }

    /// `containers.<name>.build`: a Dockerfile build relative to the config.
    struct ContainerBuild: Equatable, Sendable {
        public var context: String
        public var dockerfile: String?
        public var target: String?
        public var args: [KeyValue] = []
        public init(context: String, dockerfile: String? = nil, target: String? = nil, args: [KeyValue] = []) {
            self.context = context; self.dockerfile = dockerfile; self.target = target; self.args = args
        }
    }

    /// A declared container. Fields the app does not edit (command, workdir,
    /// user) stay untouched in the YAML.
    struct Container: Equatable, Sendable, Identifiable {
        public var name: String
        public var image: String?
        public var build: ContainerBuild?
        public var ports: [String] = []
        public var env: [KeyValue] = []
        public var volumes: [String] = []
        public var restart: String?
        public var id: String { name }
        public init(name: String, image: String? = nil, build: ContainerBuild? = nil, ports: [String] = [],
                    env: [KeyValue] = [], volumes: [String] = [], restart: String? = nil) {
            self.name = name; self.image = image; self.build = build; self.ports = ports
            self.env = env; self.volumes = volumes; self.restart = restart
        }

        static let editedKeys: Set<String> = ["image", "build", "ports", "env", "volumes", "restart"]
    }

    /// When `docker compose up` builds images.
    enum ComposeBuild: String, CaseIterable, Sendable { case missing, always, never }

    /// A `composeFiles` entry: a bare path or the long form with options.
    struct ComposeFile: Equatable, Sendable, Identifiable {
        public var file: String
        public var profiles: [String] = []
        public var envFiles: [String] = []
        public var build: ComposeBuild = .missing
        public var id: String { file }
        public init(file: String, profiles: [String] = [], envFiles: [String] = [], build: ComposeBuild = .missing) {
            self.file = file; self.profiles = profiles; self.envFiles = envFiles; self.build = build
        }

        /// Without options the entry is written as a bare path.
        public var isShortForm: Bool { profiles.isEmpty && envFiles.isEmpty && build == .missing }

        /// `docker compose -p` name, byte for byte as the CLI derives it:
        /// `{vm}-{file stem}` lowercased, other bytes collapse into one `-`.
        public func projectName(vm: String) -> String {
            let stem = URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
            var out = ""
            for (index, byte) in Array((vm + "-" + (stem.isEmpty ? "compose" : stem)).utf8).enumerated() {
                let character = Character(Unicode.Scalar(byte))
                if character.isASCII, character.isLowercase || character.isNumber || index > 0 && (byte == 0x2D || byte == 0x5F) {
                    out.append(character)
                } else if character.isASCII, character.isUppercase {
                    out.append(Character(character.lowercased()))
                } else if !out.hasSuffix("-") {
                    out.append("-")
                }
            }
            let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            return trimmed.isEmpty ? "vzctl" : trimmed
        }
    }
}

// MARK: - YAML

extension TopologyDocument.Container {
    /// Edited fields only; empty lists and unset values are left out.
    var editedFields: [YAMLValue.Field] {
        var fields: [YAMLValue.Field] = []
        if let image { fields.append(.init("image", .string(image))) }
        if let build { fields.append(.init("build", build.value)) }
        if !ports.isEmpty { fields.append(.init("ports", .strings(ports))) }
        if !env.isEmpty { fields.append(.init("env", .pairs(env))) }
        if !volumes.isEmpty { fields.append(.init("volumes", .strings(volumes))) }
        if let restart { fields.append(.init("restart", .string(restart))) }
        return fields
    }
}

extension TopologyDocument.ContainerBuild {
    var value: YAMLValue {
        var fields: [YAMLValue.Field] = [.init("context", .string(context))]
        if let dockerfile { fields.append(.init("dockerfile", .string(dockerfile))) }
        if let target { fields.append(.init("target", .string(target))) }
        if !args.isEmpty { fields.append(.init("args", .pairs(args))) }
        return .mapping(fields)
    }
}

extension TopologyDocument.ComposeFile {
    var value: YAMLValue {
        guard !isShortForm else { return .string(file) }
        var fields: [YAMLValue.Field] = [.init("file", .string(file))]
        if !profiles.isEmpty { fields.append(.init("profiles", .strings(profiles))) }
        if !envFiles.isEmpty { fields.append(.init("envFiles", .strings(envFiles))) }
        if build != .missing { fields.append(.init("build", .string(build.rawValue))) }
        return .mapping(fields)
    }
}

private extension YAMLValue {
    static func pairs(_ values: [TopologyDocument.KeyValue]) -> YAMLValue {
        .mapping(values.map { .init($0.key, .string($0.value)) })
    }
}

// MARK: - Decoding

extension TopologyDocument {
    /// Reads a VM's workloads. Only shapes are checked here; the rules live in validation.
    static func decodeWorkloads(_ vm: YAMLValue, _ path: String) throws -> (containers: [Container], compose: [ComposeFile]) {
        let containers = try (mapping(vm["containers"], path + ".containers") ?? []).map { field in
            try decodeContainer(field.key, field.value, path + ".containers." + field.key)
        }
        let compose = try (sequence(vm["composeFiles"], path + ".composeFiles") ?? []).enumerated().map { index, item in
            try decodeCompose(item, "\(path).composeFiles.\(index)")
        }
        return (containers, compose)
    }

    private static func decodeContainer(_ name: String, _ value: YAMLValue, _ path: String) throws -> Container {
        guard value.fields != nil else { throw invalid(path) }
        return Container(name: name, image: try scalar(value["image"], path + ".image"),
                         build: try value["build"].flatMap { $0 == .null ? nil : try decodeBuild($0, path + ".build") },
                         ports: try strings(value["ports"], path + ".ports"), env: try pairs(value["env"], path + ".env"),
                         volumes: try strings(value["volumes"], path + ".volumes"), restart: try scalar(value["restart"], path + ".restart"))
    }

    private static func decodeBuild(_ value: YAMLValue, _ path: String) throws -> ContainerBuild {
        guard value.fields != nil, let context = try scalar(value["context"], path + ".context") else { throw invalid(path + ".context") }
        return ContainerBuild(context: context, dockerfile: try scalar(value["dockerfile"], path + ".dockerfile"),
                              target: try scalar(value["target"], path + ".target"), args: try pairs(value["args"], path + ".args"))
    }

    private static func decodeCompose(_ value: YAMLValue, _ path: String) throws -> ComposeFile {
        if let file = value.string { return ComposeFile(file: file) }
        guard value.fields != nil, let file = try scalar(value["file"], path + ".file") else { throw invalid(path + ".file") }
        let build = try scalar(value["build"], path + ".build").map { text in
            guard let build = ComposeBuild(rawValue: text) else { throw invalid(path + ".build") }
            return build
        }
        return ComposeFile(file: file, profiles: try strings(value["profiles"], path + ".profiles"),
                           envFiles: try strings(value["envFiles"], path + ".envFiles"), build: build ?? .missing)
    }

    private static func mapping(_ value: YAMLValue?, _ path: String) throws -> [YAMLValue.Field]? {
        guard let value, value != .null else { return nil }
        guard let fields = value.fields else { throw invalid(path) }
        return fields
    }

    private static func sequence(_ value: YAMLValue?, _ path: String) throws -> [YAMLValue]? {
        guard let value, value != .null else { return nil }
        guard let items = value.items else { throw invalid(path) }
        return items
    }

    /// Strings, numbers and booleans read as text, as Docker sees them.
    private static func scalar(_ value: YAMLValue?, _ path: String) throws -> String? {
        switch value {
        case nil, .null: nil
        case let .string(text): text
        case let .int(number): String(number)
        case let .double(number): String(number)
        case let .bool(flag): String(flag)
        default: throw invalid(path)
        }
    }

    private static func strings(_ value: YAMLValue?, _ path: String) throws -> [String] {
        try (sequence(value, path) ?? []).map { item in
            guard let text = try scalar(item, path) else { throw invalid(path) }
            return text
        }
    }

    private static func pairs(_ value: YAMLValue?, _ path: String) throws -> [KeyValue] {
        try (mapping(value, path) ?? []).map { KeyValue($0.key, try scalar($0.value, path + "." + $0.key) ?? "") }
    }
}
