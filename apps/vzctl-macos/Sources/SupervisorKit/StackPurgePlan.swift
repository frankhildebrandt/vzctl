import Foundation

/// A read-only CLI snapshot, scoped to the registry entry that returned it.
/// The CLI stack ID (project:stack) is never used as a REST path.
public struct StackPurgePlan: Sendable {
    public enum Decision: String, Decodable, Sendable {
        case delete, keep, unresolved
    }

    public struct Item: Decodable, Sendable {
        public let action: Decision
        public let kind, name, owner, reason: String
        public let vm_id, instance_id, state, host, path, cidr: String?
        public let external, read_only: Bool?

        fileprivate var complete: Bool {
            guard !kind.isEmpty, !name.isEmpty, !owner.isEmpty, !reason.isEmpty else { return false }
            if kind == "image" { return action == .keep && read_only == true }
            if kind == "volume" { return action == .keep && path?.isEmpty == false }
            if kind == "disk", external == nil || path?.isEmpty != false { return false }
            if action == .delete, kind == "vm" || kind == "disk" {
                return vm_id?.isEmpty == false && instance_id?.isEmpty == false && path?.isEmpty == false
            }
            return true
        }
    }

    public let registryID, stackID, planID, configRevision: String
    public let actions: [Item]
    public let executable: Bool

    struct Envelope: Decodable, Sendable {
        struct Summary: Decodable { let changed: Bool; let actions: Int }
        let apiVersion, command, status, plan_id, stack_id, config_revision: String
        let exit_code: Int
        let dry_run, executable: Bool
        let actions: [Item]
        let summary: Summary
    }

    init(registryID: String, envelope: Envelope) throws {
        guard envelope.apiVersion == "vzctl.dev/v1", envelope.command == "down",
              envelope.status == "ok", envelope.exit_code == 0, envelope.dry_run,
              !envelope.summary.changed, envelope.summary.actions == envelope.actions.count,
              !envelope.actions.isEmpty, envelope.actions.allSatisfy(\.complete),
              !envelope.stack_id.isEmpty,
              envelope.plan_id.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              envelope.config_revision.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        self.registryID = registryID
        stackID = envelope.stack_id
        planID = envelope.plan_id
        configRevision = envelope.config_revision
        actions = envelope.actions
        executable = envelope.executable && !actions.contains { $0.action == .unresolved }
    }

    public func permitsRemoval(of id: String) -> Bool { executable && registryID == id }
}
