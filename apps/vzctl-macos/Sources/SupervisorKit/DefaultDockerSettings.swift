import Foundation

/// Effective settings of the default Docker VM (`config/default-docker.yaml`,
/// see `docs/docker.md`). Sizes are `auto` or fixed (`4`, `8GiB`, `80G`);
/// durations read like `30m`, `24h` or `0`.
public struct DefaultDockerSettings: Decodable, Equatable, Sendable {
    public struct Bounds: Equatable, Sendable {
        public var min: String
        public var max: String
    }

    public struct Autosize: Decodable, Equatable, Sendable {
        public var cpus: Bounds
        public var memory: Bounds
        public var disk: Bounds

        public init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            cpus = try Self.bounds(fields, .cpus)
            memory = try Self.bounds(fields, .memory)
            disk = try Self.bounds(fields, .disk)
        }

        private enum CodingKeys: CodingKey { case cpus, memory, disk }

        private static func bounds(_ fields: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> Bounds {
            var pair = try fields.nestedUnkeyedContainer(forKey: key)
            let min = try (try? pair.decode(Int.self)).map(String.init) ?? pair.decode(String.self)
            let max = try (try? pair.decode(Int.self)).map(String.init) ?? pair.decode(String.self)
            return Bounds(min: min, max: max)
        }
    }

    public struct Prune: Decodable, Equatable, Sendable {
        public var every: String
        public var stoppedContainersAfter: String
        public var buildCacheAfter: String
    }

    public var enabled: Bool
    public var image: String
    public var cpus: String
    public var memory: String
    public var disk: String
    public var autosize: Autosize
    public var idleStop: String
    public var prune: Prune
    /// `afterPrune` or `never`.
    public var trim: String

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try fields.decode(Bool.self, forKey: .enabled)
        image = try fields.decode(String.self, forKey: .image)
        cpus = try fields.decodeText(.cpus)
        memory = try fields.decodeText(.memory)
        disk = try fields.decodeText(.disk)
        autosize = try fields.decode(Autosize.self, forKey: .autosize)
        idleStop = try fields.decode(String.self, forKey: .idleStop)
        prune = try fields.decode(Prune.self, forKey: .prune)
        trim = try fields.decode(String.self, forKey: .trim)
    }

    private enum CodingKeys: CodingKey {
        case enabled, image, cpus, memory, disk, autosize, idleStop, prune, trim
    }

    /// Each editable key path with its JSON value. CPU counts go out as
    /// numbers, everything else as written.
    private var fields: [(path: [String], value: Any)] {
        [
            (["enabled"], enabled), (["image"], image),
            (["cpus"], Self.count(cpus)), (["memory"], memory), (["disk"], disk),
            (["autosize", "cpus"], [Self.count(autosize.cpus.min), Self.count(autosize.cpus.max)]),
            (["autosize", "memory"], [autosize.memory.min, autosize.memory.max]),
            (["autosize", "disk"], [autosize.disk.min, autosize.disk.max]),
            (["idleStop"], idleStop),
            (["prune", "every"], prune.every),
            (["prune", "stoppedContainersAfter"], prune.stoppedContainersAfter),
            (["prune", "buildCacheAfter"], prune.buildCacheAfter),
            (["trim"], trim),
        ]
    }

    /// `overrides` (the keys set in the file) with every field that differs
    /// from `original` written in. Untouched fields keep following the
    /// defaults, so the file never pins a value the user did not choose.
    func overrides(_ overrides: [String: Any], from original: Self) -> [String: Any] {
        var result = overrides
        for (field, before) in zip(fields, original.fields)
        where !(field.value as AnyObject).isEqual(before.value) {
            Self.set(field.value, at: field.path[...], in: &result)
        }
        return result
    }

    private static func count(_ text: String) -> Any {
        Int(text.trimmingCharacters(in: .whitespaces)) ?? text
    }

    private static func set(_ value: Any, at path: ArraySlice<String>, in object: inout [String: Any]) {
        guard let key = path.first else { return }
        if path.count == 1 { object[key] = value; return }
        var child = object[key] as? [String: Any] ?? [:]
        set(value, at: path.dropFirst(), in: &child)
        object[key] = child
    }
}
