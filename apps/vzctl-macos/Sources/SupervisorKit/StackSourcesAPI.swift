import Foundation

/// Git sources of a stack (`/v1/stacks/{id}/sources…`); a protocol so the
/// view model can be tested without a supervisor.
public protocol StackSourcesAPI: Sendable {
    func stackSources(_ stackID: String) async throws -> StackSources
    func fetchStackSources(_ stackID: String) async throws
    func updateStackSources(_ stackID: String, confirm: Bool, trustHooks: String?) async throws -> String
    func changeStackSources(_ stackID: String, _ change: StackSourcesChange) async throws -> StackSources
    func stackSourceBranches(_ stackID: String, source: String) async throws -> [StackSourceBranch]
    func resetStackSource(_ stackID: String, source: String) async throws -> StackSources
    func switchStackSource(_ stackID: String, source: String, ref: String?) async throws -> StackSources
    /// Incomplete apply journal of the stack, `nil` when there is none.
    func stackJournal(_ stackID: String) async throws -> StackPlan.Journal?
    /// Starts `apply --resume` or `apply --abort` as a stack job.
    func recoverStackJournal(_ stackID: String, _ operation: StackOperation, journalID: String) async throws -> String
}

extension SupervisorClient: StackSourcesAPI {
    private func sourcesRoute(_ stackID: String, _ suffix: String = "") -> String {
        "/v1/stacks/\(Self.segment(stackID))/sources" + suffix
    }

    public func stackSources(_ stackID: String) async throws -> StackSources {
        guard case let .json(data) = try await request(path: sourcesRoute(stackID)) else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        return try StackSources.decode(data)
    }

    /// Asks the watcher to fetch now, even when paused or without `poll`.
    public func fetchStackSources(_ stackID: String) async throws {
        _ = try await request(.post, path: sourcesRoute(stackID, "/fetch"))
    }

    /// Starts `stack sources update` as a job. `confirm` applies breaking plans
    /// and runs the current hooks; `trustHooks` stores the hash the user saw so
    /// later auto-updates may run the same hooks.
    public func updateStackSources(_ stackID: String, confirm: Bool, trustHooks: String? = nil) async throws -> String {
        var fields: [String: Any] = ["confirm": confirm]
        if let trustHooks { fields["trustHooks"] = trustHooks }
        let body = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        guard case let .accepted(jobID) = try await request(.post, path: sourcesRoute(stackID, "/update"), body: body) else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        return jobID
    }

    public func changeStackSources(_ stackID: String, _ change: StackSourcesChange) async throws -> StackSources {
        guard case let .json(data) = try await request(.put, path: sourcesRoute(stackID, "/settings"), body: change.body()) else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        return try StackSources.decode(data)
    }

    public func stackSourceBranches(_ stackID: String, source: String) async throws -> [StackSourceBranch] {
        struct BranchList: Decodable, Sendable { let branches: [StackSourceBranch] }
        return try await get(sourcesRoute(stackID, "/\(Self.segment(source))/branches"), as: BranchList.self).branches
    }

    public func stackJournal(_ stackID: String) async throws -> StackPlan.Journal? {
        try await stackPlan(stackID).journal
    }

    public func recoverStackJournal(_ stackID: String, _ operation: StackOperation, journalID: String) async throws -> String {
        guard operation == .resume || operation == .abort else { throw SupervisorProtocolError.unexpectedResponse }
        return try await startStackOperation(operation, projectID: stackID, journalID: journalID)
    }

    public func resetStackSource(_ stackID: String, source: String) async throws -> StackSources {
        try await changeWorktree(stackID, source: source, action: "reset", fields: ["confirm": true])
    }

    /// A nil ref returns to the branch from before the temporary checkout.
    public func switchStackSource(_ stackID: String, source: String, ref: String?) async throws -> StackSources {
        let fields = ["ref": ref.map { $0 as Any } ?? NSNull()]
        return try await changeWorktree(stackID, source: source, action: "switch", fields: fields)
    }

    private func changeWorktree(_ stackID: String, source: String, action: String,
                                fields: [String: Any]) async throws -> StackSources {
        let body = try JSONSerialization.data(withJSONObject: fields)
        let path = sourcesRoute(stackID, "/\(Self.segment(source))/\(action)")
        guard case let .json(data) = try await request(.post, path: path, body: body) else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        return try StackSources.decode(data)
    }
}
