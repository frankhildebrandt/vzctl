import Foundation

/// Lifecycle jobs of the default Docker VM (`POST /v1/docker/default/{action}`).
public enum DefaultDockerAction: Sendable {
    /// Creates the VM if needed, applies its learned size, starts it and waits for Docker.
    case ensure
    case stop
    /// Prunes and trims now; an idle VM may also be stopped.
    case cleanUp

    var path: String {
        switch self {
        case .ensure: "/v1/docker/default/ensure"
        case .stop: "/v1/docker/default/stop"
        case .cleanUp: "/v1/docker/default/maintain"
        }
    }

    var body: Data? { self == .cleanUp ? Data(#"{"now":true}"#.utf8) : nil }
}

private struct Envelope<Summary: Decodable & Sendable>: Decodable, Sendable { let summary: Summary }

private struct ConfigSummary: Decodable, Sendable { let settings: DefaultDockerSettings }

extension SupervisorClient {
    public func defaultDockerStatus() async throws -> DefaultDockerStatus {
        try await get("/v1/docker/default", as: Envelope<DefaultDockerStatus>.self).summary
    }

    public func defaultDockerSettings() async throws -> DefaultDockerSettings {
        try await get("/v1/docker/default/config", as: Envelope<ConfigSummary>.self).summary.settings
    }

    /// Writes the fields of `edited` that differ from `original` into the
    /// file's current overrides; returns the effective settings.
    public func saveDefaultDockerSettings(_ edited: DefaultDockerSettings,
                                          from original: DefaultDockerSettings) async throws -> DefaultDockerSettings {
        guard case let .json(data) = try await request(path: "/v1/docker/default/config"),
              let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let summary = envelope["summary"] as? [String: Any] else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        let overrides = edited.overrides(summary["overrides"] as? [String: Any] ?? [:], from: original)
        let body = try JSONSerialization.data(withJSONObject: overrides, options: [.sortedKeys])
        guard case let .json(saved) = try await request(.put, path: "/v1/docker/default/config", body: body) else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        return try JSONDecoder().decode(Envelope<ConfigSummary>.self, from: saved).summary.settings
    }

    /// Runs `action` as a supervisor job and waits for it; a failed job throws its error.
    public func runDefaultDocker(_ action: DefaultDockerAction) async throws {
        guard case let .accepted(jobID) = try await request(.post, path: action.path, body: action.body) else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        let job = try await waitForJob(jobID)
        guard job.status == .succeeded else {
            if let detail = job.error ?? job.log.last {
                throw NativeMessage(verbatim: detail)
            }
            throw NativeMessage("Der Auftrag für die Default-Docker-VM ist fehlgeschlagen.", "The default Docker VM job failed.")
        }
    }

    /// Containers of `default/docker`; read without starting the VM.
    public func defaultDockerContainers() async throws -> ContainerResources {
        try await containerResources(scope: DefaultDocker.project)
    }
}
