import Foundation

/// Where the disks of a VM live, and whether that place is within reach.
public struct StoragePlace: Decodable, Hashable, Sendable {
    public enum State: String, Decodable, Sendable { case available, missing, denied, waiting }
    /// `internal` or the UUID of a volume.
    public let location: String
    public let volume: String?
    public let state: State

    public init(location: String, volume: String? = nil, state: State = .available) {
        self.location = location
        self.volume = volume
        self.state = state
    }

    public var name: String { volume ?? location }

    /// Short state for a pill; nil while the place is within reach.
    public var problem: NativeMessage? {
        switch state {
        case .available: nil
        case .missing: NativeMessage("Datenträger „\(name)“ fehlt", "Volume “\(name)” is missing")
        case .denied: NativeMessage("Kein Zugriff auf „\(name)“", "No access to “\(name)”")
        case .waiting: NativeMessage("Zugriff auf „\(name)“ bestätigen", "Allow access to “\(name)”")
        }
    }

    /// What to do about the problem.
    public var remedy: NativeMessage? {
        switch state {
        case .available: nil
        case .missing: NativeMessage("Schließe den Datenträger „\(name)“ an und versuche es erneut.",
                                     "Connect the volume “\(name)” and try again.")
        case .denied:
            NativeMessage("Erlaube vzctl in den Systemeinstellungen unter Datenschutz den Zugriff auf Wechselmedien.",
                          "Allow vzctl to access removable volumes under Privacy in System Settings.")
        case .waiting:
            NativeMessage("macOS fragt, ob vz-supervisor auf Wechselmedien zugreifen darf. Erlaube es und versuche es erneut.",
                          "macOS asks whether vz-supervisor may access removable volumes. Allow it and try again.")
        }
    }
}

/// `vzctl storage status`: volumes of this Mac and what lives on them.
public struct StorageStatus: Decodable, Sendable {
    public struct Volume: Decodable, Identifiable, Sendable {
        public let uuid: String?
        public let name: String
        public let mount, filesystem: String?
        public let state: StoragePlace.State
        public let usable: Bool
        public let problem: String?
        public let free_bytes: Int64?
        public var id: String { uuid ?? mount ?? name }
    }
    public struct Stack: Decodable, Identifiable, Sendable {
        public struct VM: Decodable, Sendable {
            public let id: String
            public let storage: StoragePlace
        }
        public let name: String
        /// `default`, `internal` or the UUID of a volume.
        public let choice: String
        public let vms: [VM]
        public var id: String { name }
    }
    public struct Shortage: Equatable, Identifiable, Sendable {
        public let place: StoragePlace
        public let vms: [String]
        public var id: String { place.location }
    }

    public let `default`, library: StoragePlace
    public let volumes: [Volume]
    public let stacks: [Stack]

    /// Places out of reach that VMs or the image library need.
    public var shortages: [Shortage] {
        let users = Dictionary(grouping: stacks.flatMap(\.vms).filter { $0.storage.problem != nil }, by: \.storage)
        var places = Set(users.keys)
        if library.problem != nil { places.insert(library) }
        return places.map { Shortage(place: $0, vms: (users[$0] ?? []).map(\.id).sorted()) }
            .sorted { $0.place.name < $1.place.name }
    }
}

/// A move or a new default. Targets are `internal`, a volume UUID or, for a
/// stack, `default`.
public enum StorageChange: Equatable, Sendable {
    case setDefault(volume: String, migrate: Bool)
    case moveStack(String, volume: String)

    var path: String {
        switch self {
        case .setDefault: "/v1/storage/default"
        case .moveStack(let stack, _): "/v1/storage/stacks/" + SupervisorClient.segment(stack)
        }
    }

    var body: [String: Any] {
        switch self {
        case .setDefault(let volume, let migrate): ["volume": volume, "migrate": migrate]
        case .moveStack(_, let volume): ["volume": volume]
        }
    }
}

extension SupervisorClient {
    public func storageStatus() async throws -> StorageStatus {
        struct Envelope: Decodable, Sendable { let summary: StorageStatus }
        return try await get("/v1/storage", as: Envelope.self).summary
    }

    /// Starts the change as a supervisor job, which outlives this client.
    public func startStorageChange(_ change: StorageChange) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: change.body, options: [.sortedKeys])
        do {
            guard case let .accepted(jobID) = try await request(.post, path: change.path, body: body) else {
                throw SupervisorProtocolError.unexpectedResponse
            }
            return jobID
        } catch let error as SupervisorAPIError where error.status == 409 {
            throw NativeMessage("Es läuft bereits ein Umzug. Bitte warte, bis er fertig ist.",
                                "A move is already running. Wait for it to finish.")
        }
    }

    /// The storage job that is running now, also one that another client started.
    public func runningStorageJob() async throws -> String? {
        struct Jobs: Decodable, Sendable {
            struct Row: Decodable, Sendable { let jobId: String; let kind: String?; let status: String }
            let jobs: [Row]
        }
        return try await get("/v1/jobs", as: Jobs.self).jobs.first {
            $0.kind?.hasPrefix("storage.") == true && ($0.status == "running" || $0.status == "queued")
        }?.jobId
    }

    /// Follows a storage job; a failed one throws its error.
    public func followStorageJob(_ id: String, progress: @Sendable (SupervisorJob) async -> Void) async throws {
        while true {
            let current = try await job(id)
            await progress(current)
            switch current.status {
            case .succeeded: return
            case .failed: throw NativeMessage(verbatim: current.error ?? current.log.last ?? "storage job failed")
            case .queued, .running: try await Task.sleep(for: .milliseconds(500))
            }
        }
    }
}
