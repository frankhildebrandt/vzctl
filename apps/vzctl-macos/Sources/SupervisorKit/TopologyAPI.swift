import CryptoKit
import Foundation

/// All routes derive from the registry entry chosen in this window.
public protocol TopologyFiles: Sendable {
    func config() async throws -> String
    func diagram() async throws -> String?
    func write(_ file: ProjectTopologyFiles.File, text: String, expected: String?) async throws
    func validate() async throws -> Bool
}

public struct ProjectTopologyFiles: TopologyFiles {
    private let client: SupervisorClient
    private let project: SupervisorProject
    private var base: String { "/v1/stacks/" + SupervisorClient.segment(project.id) }

    public init(client: SupervisorClient, project: SupervisorProject) {
        self.client = client
        self.project = project
    }

    public func config() async throws -> String {
        guard case let .text(yaml) = try await client.request(path: base + "/config") else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        return yaml
    }

    public func diagram() async throws -> String? {
        do {
            guard case let .json(bytes) = try await client.request(path: base + "/diagram"),
                  let json = String(data: bytes, encoding: .utf8) else { throw SupervisorProtocolError.unexpectedResponse }
            return json
        } catch let error as SupervisorAPIError {
            let path = URL(fileURLWithPath: project.path).appendingPathComponent(".vzctl/diagram.json").path
            let missing = error.message == "not found: " + path
            // Older supervisors used 500/internal for exactly this missing file.
            if missing && ((error.status == 404 && error.code == "not_found") ||
                           (error.status == 500 && error.code == "internal")) { return nil }
            throw error
        }
    }

    public enum File: String, Sendable { case config, diagram }

    public func write(_ file: File, text: String, expected: String?) async throws {
        let type = file == .config ? "text/yaml" : "application/json"
        let revision = expected.map { source in
            SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        } ?? "missing"
        do {
            guard case let .json(body) = try await client.request(
                .put, path: base + "/" + file.rawValue + "/if-current?revision=" + revision,
                body: Data(text.utf8), contentType: type + "; charset=utf-8"
            ), try JSONDecoder().decode(Acknowledgment.self, from: body).ok else {
                throw SupervisorProtocolError.unexpectedResponse
            }
        } catch let error as SupervisorAPIError where error.status == 409 && error.code == "conflict" {
            throw TopologyWriteError.conflict
        } catch let error as SupervisorAPIError where error.status == 404 && error.message == "stack sub-route" {
            throw TopologyWriteError.unsupported
        }
    }

    public func validate() async throws -> Bool {
        do {
            guard case .json = try await client.request(.post, path: base + "/validate") else {
                throw SupervisorProtocolError.unexpectedResponse
            }
            return true
        } catch let error as SupervisorAPIError where error.cliStatus == "fail" || (error.exitCode ?? 0) != 0 {
            return false
        }
    }

    private struct Acknowledgment: Decodable { let ok: Bool }
}

enum TopologyWriteError: LocalizedError {
    case conflict, unsupported
    var errorDescription: String? { message.errorDescription }

    var message: NativeMessage {
        switch self {
        case .conflict: NativeMessage("Die Datei wurde seit dem Laden geändert. Bitte öffne die Topologie erneut.",
                                      "The file has changed since it was loaded. Reopen the topology.")
        case .unsupported: NativeMessage("Bitte aktualisiere den Supervisor, um mit Konfliktprüfung zu speichern.",
                                         "Update the supervisor to save with conflict detection.")
        }
    }
}
