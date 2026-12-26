import Foundation

/// `GET /v1/docker/default`: state, sizes and housekeeping of `default/docker`
/// (`vzctl docker default status` plus the supervisor's last run).
public struct DefaultDockerStatus: Decodable, Equatable, Sendable {
    /// One size; a configured value may be `auto`.
    public struct Size: Decodable, Equatable, Sendable {
        public let cpus: String
        public let memory: String
        public let disk: String
        /// Why the next size differs (`learned` only).
        public let reasons: [String]

        public init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            cpus = try fields.decodeText(.cpus)
            memory = try fields.decodeText(.memory)
            disk = try fields.decodeText(.disk)
            reasons = try fields.decodeIfPresent([String].self, forKey: .reasons) ?? []
        }

        private enum CodingKeys: CodingKey { case cpus, memory, disk, reasons }
    }

    public struct Resources: Decodable, Equatable, Sendable {
        public let configured: Size
        /// The size the VM runs with; nil before it was created.
        public let active: Size?
        /// Memory the running guest opened so far; nil when not known.
        public let memoryOpen: String?
        /// The size it takes at its next start.
        public let learned: Size?
    }

    public struct Reclaimed: Decodable, Equatable, Sendable {
        public let dockerBytes: Int64
        public let hostBytes: Int64
    }

    /// One maintenance run, by the CLI or the supervisor.
    public struct Run: Decodable, Equatable, Sendable {
        public let at: String?
        public let actions: [String]
        public let keptBecause: String?
        public let reclaimed: Reclaimed?
        public let skipped: String?
    }

    public struct Activity: Decodable, Equatable, Sendable { public let lastUsed: String? }

    public struct Maintenance: Decodable, Equatable, Sendable {
        public let lastPrune: String?
        public let lastTrim: String?
        public let lastRun: Run?
    }

    /// The supervisor's periodic maintenance (`default-docker-status.json`).
    public struct Controller: Decodable, Equatable, Sendable {
        /// Outcome of the last run; `state` is `Degraded` with a `reason`
        /// when the run failed.
        public struct Outcome: Decodable, Equatable, Sendable {
            public let state: String
            public let reason: String?
            public let message: String?
            public let at: String?
        }
        public let lastStatus: Outcome?
    }

    public let vmId: String
    /// `missing`, `stopped`, `starting`, `running` or `stopping`.
    public let state: String
    public let enabled: Bool
    public let image: String
    public let idleStop: String?
    /// Earliest idle-stop of the running VM; nil when off or not running.
    public let idleStopAt: String?
    public let resources: Resources
    public let activity: Activity
    public let maintenance: Maintenance
    public let controller: Controller?

    public var isRunning: Bool { state == "running" }
    public var exists: Bool { state != "missing" }
}

extension KeyedDecodingContainer {
    /// A setting that is text (`auto`, `4GiB`) or a number (`4`).
    func decodeText(_ key: Key) throws -> String {
        if let number = try? decode(Int.self, forKey: key) { return String(number) }
        return try decode(String.self, forKey: key)
    }
}
