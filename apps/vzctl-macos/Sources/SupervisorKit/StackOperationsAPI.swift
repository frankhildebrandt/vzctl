import Foundation

public enum StackOperation: String, Decodable, Sendable {
    case up, apply, down, purge, resume, abort
    /// Git sources update (`stack sources update`), manual or by auto-apply.
    case sourcesUpdate = "sources.update"

    var route: String {
        switch self {
        case .resume, .abort: "recover"
        case .sourcesUpdate: "sources/update"
        default: rawValue
        }
    }

    /// `kind` of the supervisor job this operation runs as.
    var jobKind: String {
        switch self {
        case .resume, .abort: "stack.apply"
        case .purge: "stack.down"
        case .sourcesUpdate: "stack." + rawValue
        default: "stack." + route
        }
    }

    public func allowsForce(mode: String?, purge: Bool?) -> Bool {
        switch self {
        case .up, .apply: true
        case .resume: purge != true && (mode == "up" || mode == "apply")
        default: false
        }
    }

    var parameters: [String: Bool] {
        switch self {
        case .resume: ["resume": true]
        case .abort: ["abort": true]
        case .up, .apply, .down, .purge, .sourcesUpdate: [:]
        }
    }
}

public struct StackPlan: Decodable, Sendable {
    public struct Action: Decodable, Sendable, Equatable {
        public let action, kind, name, reason: String
        public let breaking: Bool
    }
    /// Incomplete apply journal, as `plan`/`diff` report it.
    public struct Journal: Decodable, Sendable, Equatable {
        public let id, step, status: String
        public let mode, error: String?
        public let purge: Bool?
        /// The desired config still matches: `apply --resume` can continue it.
        public let resumable: Bool
    }
    public let actions: [Action]
    public var journal: Journal? = nil
}

public struct StackStatus: Decodable, Sendable {
    public struct ActiveJob: Decodable, Sendable, Equatable {
        public let jobId, projectId, projectPath: String
        public let operation: StackOperation
        public let status: SupervisorJob.Status

        func matches(_ project: SupervisorProject) -> Bool {
            !jobId.isEmpty && projectId == project.id && projectPath == project.path &&
                (status == .queued || status == .running)
        }
    }

    public let activeJob: ActiveJob?
    public struct Inventory: Decodable, Sendable {
        public let phase: String
        public let items: [ProjectVM]
        let project, stack_id: String?
    }

    public struct Health: Decodable, Sendable {
        public struct Summary: Decodable, Sendable {
            public let health, checks, message: String?
        }
        public struct Warning: Decodable, Sendable {
            public let message: String
            public let code, severity: String?

            public func displayMessage(_ l: NativeLanguage) -> String {
                // Configured host probes share this code and include their name in the message.
                if code == "DNS_HOST_PROBE_FAIL", message == "host DNS listener is not healthy" {
                    return l("Host-DNS-Prüfung fehlgeschlagen", "Host DNS check failed")
                }
                if code == "VOLUME_UNAVAILABLE" {
                    return l("Ein Datenträger mit VMs ist nicht erreichbar. Schließe ihn an.", message)
                }
                return message
            }
        }
        public let summary: Summary
        public let warnings: [Warning]?
    }

    public struct Recovery: Decodable, Sendable {
        public struct Journal: Decodable, Sendable, Equatable {
            public let id, status, step: String
            public let mode, error: String?
            /// An older supervisor may not distinguish down from down --purge.
            public let purge: Bool?
        }
        public struct Lease: Decodable, Sendable {
            public let holder, expires_at: String?
            public func blocks(at now: Date) -> Bool {
                guard let holder, !holder.isEmpty, let expires_at,
                      let expiry = try? Date(expires_at, strategy: .iso8601) else { return true }
                return expiry > now
            }
        }
        public let journal: Journal?
        public let lease: Lease?

        /// Some client holds the lease, for instance `vzctl apply` in a terminal.
        public func isActive(at now: Date) -> Bool { lease?.blocks(at: now) == true }

        enum CodingKeys: CodingKey { case journal, lease }
        public init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            // A missing key or unknown journal state must not look like a clear lease.
            journal = try fields.decode(Journal?.self, forKey: .journal)
            lease = try fields.decode(Lease?.self, forKey: .lease)
            if let journal, journal.id.isEmpty || journal.step.isEmpty ||
                !["pending", "running", "failed"].contains(journal.status) {
                throw SupervisorProtocolError.unexpectedResponse
            }
        }
    }

    public let inventory: Inventory?
    public let ingress: ProjectIngress?
    public let health: Health?
    public let healthError: String?
    public let recovery: Recovery?

    private enum Keys: CodingKey { case activeJob, sections, stack, ingress, health, apply, data, ok, stderr }
    public init(from decoder: any Decoder) throws {
        let root = try decoder.container(keyedBy: Keys.self)
        activeJob = try root.decodeIfPresent(ActiveJob.self, forKey: .activeJob)
        let sections = try root.nestedContainer(keyedBy: Keys.self, forKey: .sections)
        let stack = try? sections.nestedContainer(keyedBy: Keys.self, forKey: .stack)
        inventory = try? stack?.decode(Inventory.self, forKey: .data)
        let routes = try? sections.nestedContainer(keyedBy: Keys.self, forKey: .ingress)
        ingress = try? routes?.decode(ProjectIngress.self, forKey: .data)
        let report = try? sections.nestedContainer(keyedBy: Keys.self, forKey: .health)
        // Nonzero CLI exits carry the health diagnostics of degraded and critical services.
        health = try? report?.decode(Health.self, forKey: .data)
        healthError = try? report?.decode(String.self, forKey: .stderr)
        let apply = try? sections.nestedContainer(keyedBy: Keys.self, forKey: .apply)
        recovery = (try? apply?.decode(Bool.self, forKey: .ok)) == true
            ? try? apply?.decode(Recovery.self, forKey: .data) : nil
    }
}

public protocol StackOperationsAPI: Sendable {
    func stackStatus(_ id: String) async throws -> StackStatus
    func stackPlan(_ id: String) async throws -> StackPlan
    func stackPurgePlan(_ id: String) async throws -> StackPurgePlan
    func startStackOperation(_ operation: StackOperation, projectID: String, force: Bool, journalID: String?,
                             purgePlan: StackPurgePlan?) async throws -> String
    func job(_ id: String) async throws -> SupervisorJob
    func cancelJob(_ id: String) async throws
}

extension StackOperationsAPI {
    public func cancelJob(_ id: String) async throws { throw SupervisorProtocolError.unexpectedResponse }
}

extension SupervisorClient: StackOperationsAPI {
    public func stackStatus(_ id: String) async throws -> StackStatus {
        try await get("/v1/stacks/\(Self.segment(id))/status", as: StackStatus.self)
    }

    public func stackPlan(_ id: String) async throws -> StackPlan {
        // CLI plan and diff build the same action list. REST publishes it at /diff.
        try await get("/v1/stacks/\(Self.segment(id))/diff", as: StackPlan.self)
    }

    public func stackPurgePlan(_ id: String) async throws -> StackPurgePlan {
        let response = try await get("/v1/stacks/\(Self.segment(id))/purge-plan", as: StackPurgePlan.Envelope.self)
        return try StackPurgePlan(registryID: id, envelope: response)
    }

    public func startStackOperation(_ operation: StackOperation, projectID: String, force: Bool = false,
                                    journalID: String? = nil, purgePlan: StackPurgePlan? = nil) async throws -> String {
        var parameters: [String: Any] = operation.parameters
        if operation == .purge {
            guard let purgePlan, purgePlan.permitsRemoval(of: projectID), journalID == nil, !force else {
                throw SupervisorProtocolError.unexpectedResponse
            }
            parameters["planId"] = purgePlan.planID
        } else if purgePlan != nil {
            throw SupervisorProtocolError.unexpectedResponse
        }
        if operation == .resume || operation == .abort {
            guard let journalID, !journalID.isEmpty else { throw SupervisorProtocolError.unexpectedResponse }
            parameters["journalId"] = journalID
        }
        if force && [.apply, .up, .resume].contains(operation) { parameters["force"] = true }
        let body = try JSONSerialization.data(withJSONObject: parameters, options: [.sortedKeys])
        let response = try await request(.post, path: "/v1/stacks/\(Self.segment(projectID))/\(operation.route)",
                                         body: body)
        guard case let .accepted(jobID) = response else { throw SupervisorProtocolError.unexpectedResponse }
        return jobID
    }

    public func cancelJob(_ id: String) async throws {
        _ = try await request(.post, path: "/v1/jobs/\(Self.segment(id))/cancel")
    }
}
