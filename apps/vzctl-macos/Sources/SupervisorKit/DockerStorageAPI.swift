import Foundation

/// One tag of an image in a project's Docker engine.
public struct DockerImage: Decodable, Identifiable, Equatable, Sendable {
    /// `sha256:…`; several tags can share it.
    public let imageID: String
    /// Names the image in requests: its tag, else its ID.
    public let reference: String
    public let tag: String?
    public let size: String?
    public let created: String?
    /// Containers that use the image; nil when Docker does not know.
    public let containers: Int?
    public var id: String { reference }
    public var inUse: Bool { (containers ?? 0) > 0 }

    private enum CodingKeys: String, CodingKey { case imageID = "id", reference, tag, size, created, containers }
}

public struct DockerVolume: Decodable, Identifiable, Equatable, Sendable {
    public let name: String
    public let driver: String?
    public let size: String?
    public let containers: Int?
    /// Names of the containers that mount it.
    public let usedBy: [String]
    public var id: String { name }
    public var inUse: Bool { (containers ?? 0) > 0 || !usedBy.isEmpty }
}

private struct Envelope<Summary: Decodable & Sendable>: Decodable, Sendable { let summary: Summary }

/// Images and volumes of the Docker engine of one runtime project.
extension SupervisorClient {
    public func dockerImages(projectName: String) async throws -> [DockerImage] {
        struct Summary: Decodable, Sendable { let images: [DockerImage] }
        return try await get(dockerPath(projectName, "images"), as: Envelope<Summary>.self).summary.images
    }

    /// Runs as a job, since a download may take minutes.
    public func pullDockerImage(_ reference: String, projectName: String) async throws {
        let body = try JSONEncoder().encode(["image": reference])
        guard case let .accepted(jobID) = try await request(.post, path: dockerPath(projectName, "images", "pull"), body: body)
        else { throw SupervisorProtocolError.unexpectedResponse }
        let job = try await waitForJob(jobID)
        guard job.status == .succeeded else {
            throw (job.error ?? job.log.last).map { NativeMessage(verbatim: $0) }
                ?? NativeMessage("Das Image ließ sich nicht laden.", "The image could not be pulled.")
        }
    }

    public func removeDockerImage(_ reference: String, projectName: String) async throws {
        _ = try await request(.delete, path: dockerPath(projectName, "images", reference))
    }

    /// Removes images without a tag that no container uses.
    public func pruneDockerImages(projectName: String) async throws {
        _ = try await request(.post, path: dockerPath(projectName, "images", "prune"))
    }

    public func dockerVolumes(projectName: String) async throws -> [DockerVolume] {
        struct Summary: Decodable, Sendable { let volumes: [DockerVolume] }
        return try await get(dockerPath(projectName, "volumes"), as: Envelope<Summary>.self).summary.volumes
    }

    public func createDockerVolume(_ name: String, projectName: String) async throws {
        _ = try await request(.post, path: dockerPath(projectName, "volumes"), body: JSONEncoder().encode(["name": name]))
    }

    /// Deletes the volume with its data.
    public func removeDockerVolume(_ name: String, projectName: String) async throws {
        _ = try await request(.delete, path: dockerPath(projectName, "volumes", name))
    }

    /// The last 500 lines, oldest first.
    public func containerLogs(projectName: String, id: String) async throws -> String {
        struct Summary: Decodable, Sendable { let logs: String }
        return try await get(dockerPath(projectName, "containers", id, "logs"), as: Envelope<Summary>.self).summary.logs
    }

    private func dockerPath(_ project: String, _ parts: String...) -> String {
        (["/v1/projects", Self.segment(project)] + parts.map(Self.segment)).joined(separator: "/")
    }
}
