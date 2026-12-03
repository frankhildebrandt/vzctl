import Foundation

struct ProjectSecretEndpoint {
    let client: SupervisorClient
    let project: String
    private var path: String { "/v1/projects/" + SupervisorClient.segment(project) + "/oidc/secret" }

    func checkSupport() async throws {
        struct Capabilities: Decodable { let staging: Int }
        do {
            guard try await client.get(path + "/capabilities", as: Capabilities.self).staging == 1 else {
                throw SettingsError.secretStagingUnsupported
            }
        } catch is DecodingError {
            throw SettingsError.secretStagingUnsupported
        } catch let error as SupervisorAPIError where [404, 405, 501].contains(error.status) {
            throw SettingsError.secretStagingUnsupported
        }
    }

    func stage(_ content: String, in directory: ScopedDirectory) async throws -> ScopedDirectory.PendingFile {
        struct Acknowledgment: Decodable { let slot: UUID }
        let upload = ProjectSecretUpload(slot: UUID(), content: content)
        let pending = try directory.stage("", as: "uplink-secret", uploadSlot: upload.slot)
        do {
            guard case let .json(data) = try await client.request(.post, path: path, body: JSONEncoder().encode(upload)),
                  try JSONDecoder().decode(Acknowledgment.self, from: data).slot == upload.slot else {
                throw SettingsError.secretSaveFailed
            }
        } catch let error as SupervisorAPIError {
            if [404, 405, 501].contains(error.status) { throw SettingsError.secretStagingUnsupported }
            if error.status == 409 { throw SettingsError.busy }
            throw SettingsError.secretSaveFailed
        }
        try pending.finishUpload(byteCount: content.utf8.count)
        return pending
    }
}
