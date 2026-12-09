import Foundation

/// `GET /v1/stacks/{id}/sources`: Git sources of a stack as the supervisor's
/// watcher last saw them, plus the host-side switches.
public struct StackSources: Decodable, Sendable, Equatable {
    public enum State: String, Decodable, Sendable {
        case upToDate = "up_to_date"
        case updateAvailable = "update_available"
        case dirty, diverged, detached
        case wrongBranch = "wrong_branch"
        case noUpstream = "no_upstream"
        case missing, error
        case unknown

        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public struct Commit: Decodable, Sendable, Equatable, Identifiable {
        public let sha, subject, author, date: String
        public var id: String { sha }
    }

    public struct Source: Decodable, Sendable, Equatable, Identifiable {
        public let name, kind, dir, tracking: String
        public let branch, head, upstream, error: String?
        public let ahead, behind: Int
        public let dirty: Bool
        public let state: State
        public let commits: [Commit]
        public let temporaryBranch, returnBranch: String?
        public var id: String { name }
        public var canManageWorktree: Bool { kind == "path" && head != nil }

        enum CodingKeys: String, CodingKey {
            case name, kind, dir, tracking, branch, head, upstream, error, ahead, behind, dirty, state, commits
            case temporaryBranch = "temporary_branch"
            case returnBranch = "return_branch"
        }
    }

    public struct Hooks: Decodable, Sendable, Equatable {
        public let preApply, postApply: [String]?
    }

    /// An update that was pulled but not applied (gated or failed).
    public struct Pending: Decodable, Sendable, Equatable {
        public let result: String
        public let reason, since: String?
        public let breaking: [StackPlan.Action]?
        public let hooksHash: String?

        enum CodingKeys: String, CodingKey {
            case result, reason, since, breaking
            case hooksHash = "hooks_hash"
        }

        public var awaitsConfirmation: Bool { result == "awaiting_confirmation" }
        public var failed: Bool { result == "failed" }
    }

    public let autoApply: Bool
    public let pausedUntil: Date?
    public let trustedHooksHash: String?
    public let pending: Pending?
    public let pollSeconds: Double?
    public let lastFetchAt: Date?
    public let lastError: String?
    public let updateJobId: String?
    public let sources: [Source]
    public let hooks: [String: Hooks]
    public let hooksHash: String?
    public let activeJob: StackStatus.ActiveJob?

    /// No hooks, or exactly the ones the host already approved.
    public var hooksTrusted: Bool { hooksHash == nil || hooksHash == trustedHooksHash }

    public var hasUpdate: Bool { sources.contains { $0.state == .updateAvailable } }
    public var hasTemporaryCheckout: Bool { sources.contains { $0.temporaryBranch != nil } }

    public func isPaused(at now: Date = Date()) -> Bool { pausedUntil.map { $0 > now } ?? false }

    public static func decode(_ data: Data) throws -> StackSources {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(StackSources.self, from: data)
    }
}

public struct StackSourceBranch: Decodable, Sendable, Equatable, Identifiable {
    public let ref, name: String
    public var id: String { ref }
    public var isRemote: Bool { ref.hasPrefix("refs/remotes/") }
}

/// Body of `PUT /v1/stacks/{id}/sources/settings`; `nil` fields stay unchanged.
public struct StackSourcesChange: Sendable, Equatable {
    public enum Pause: Sendable, Equatable {
        case resume
        case until(Date)
        case forever
    }

    /// Host approval of the declared hooks, bound to their hash.
    public enum HookTrust: Sendable, Equatable {
        case grant(hash: String)
        case revoke
    }

    public var autoApply: Bool?
    public var pause: Pause?
    public var trust: HookTrust?
    public var dismissPending = false

    public init(autoApply: Bool? = nil, pause: Pause? = nil, trust: HookTrust? = nil, dismissPending: Bool = false) {
        self.autoApply = autoApply
        self.pause = pause
        self.trust = trust
        self.dismissPending = dismissPending
    }

    func body() throws -> Data {
        var fields: [String: Any] = [:]
        if let autoApply { fields["autoApply"] = autoApply }
        switch trust {
        case let .grant(hash): fields["trustedHooksHash"] = hash
        case .revoke: fields["trustedHooksHash"] = NSNull()
        case nil: break
        }
        switch pause {
        case .resume: fields["pausedUntil"] = NSNull()
        case let .until(date): fields["pausedUntil"] = ISO8601DateFormatter().string(from: date)
        case .forever: fields["pausedUntil"] = "forever"
        case nil: break
        }
        if dismissPending { fields["dismissPending"] = true }
        return try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    }
}
