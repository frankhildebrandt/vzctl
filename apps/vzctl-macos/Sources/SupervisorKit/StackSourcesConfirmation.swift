import Foundation

/// What the user must see before an update applies without the gate: the
/// breaking plan actions and any hooks the host has not approved yet.
public struct StackSourcesConfirmation: Sendable, Equatable, Identifiable {
    public enum Cause: Sendable, Equatable {
        /// The gate stopped an update: breaking plan or unapproved hooks.
        case awaiting
        /// The last update failed after pulling; applying again needs consent.
        case failed
    }

    public let cause: Cause
    public let reason: String?
    public let breaking: [StackPlan.Action]
    /// Commands per source, only when they still need approval.
    public let unapprovedHooks: [String: StackSources.Hooks]
    /// Hash of the shown hooks; approving stores it on the host.
    public let hooksHash: String?

    public var id: String { "\(cause)-\(hooksHash ?? "")-\(breaking.count)" }
}

extension StackSources {
    /// Consent an update needs before it can run with `confirm`, or `nil`
    /// when an ordinary (gated) update is the next step.
    public var confirmation: StackSourcesConfirmation? {
        guard let pending else { return nil }
        return StackSourcesConfirmation(cause: pending.awaitsConfirmation ? .awaiting : .failed,
                                        reason: pending.reason, breaking: pending.breaking ?? [],
                                        unapprovedHooks: hooksTrusted ? [:] : hooks, hooksHash: hooksHash)
    }
}
