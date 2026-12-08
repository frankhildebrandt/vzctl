import Foundation

/// Git sources of a stack (`/v1/stacks/{id}/sources…`); a protocol so the
/// view model can be tested without a supervisor.
public protocol StackSourcesAPI: Sendable {
    func stackSources(_ stackID: String) async throws -> StackSources
    func fetchStackSources(_ stackID: String) async throws
    func updateStackSources(_ stackID: String, confirm: Bool, trustHooks: String?) async throws -> String
    func changeStackSources(_ stackID: String, _ change: StackSourcesChange) async throws -> StackSources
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
}
