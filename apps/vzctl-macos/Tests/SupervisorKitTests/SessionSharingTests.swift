import Foundation
import Network
import Testing
@testable import SupervisorKit

/// Read a complete snapshot like the MCP process, without a request body.
private func readReports(_ path: String) async throws -> [String] {
    let connection = NWConnection(to: .unix(path: path), using: .tcp)
    connection.stateUpdateHandler = { [weak connection] state in
        if case .waiting = state { connection?.cancel() }
    }
    connection.start(queue: .global())
    defer { connection.cancel() }
    var bytes = Data()
    while true {
        let chunk = try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Data?, any Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { data, _, _, error in
                if let error { reply.resume(throwing: error) }
                else { reply.resume(returning: data) }
            }
        }
        guard let chunk, !chunk.isEmpty else { break }
        bytes.append(chunk)
    }
    return try JSONDecoder().decode([String].self, from: bytes)
}

@Test @MainActor func mcpSessionSharingIsOptInLiveAndLocal() async throws {
    let state = URL(fileURLWithPath: "/tmp/vz-share-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: state) }
    let socket = state.appending(path: "mcp/session/errors.sock")
    let session = SessionDiagnostics()
    let failure = SupervisorAPIError(status: 500, code: "cli_failed", message: "private-message",
                                     cliStatus: nil, exitCode: 24, details: Data("private-details".utf8))
    session.record(.inspection, DiagnosticIssue(failure))
    #expect(!session.sharingWithMCP)
    #expect(!FileManager.default.fileExists(atPath: socket.path))
    try await session.shareWithMCP(true, state: state)
    #expect(session.sharingWithMCP)
    let directory = socket.deletingLastPathComponent()
    let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
    #expect(attributes[.posixPermissions] as? Int == 0o700)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["errors.sock"])
    let reports = try await readReports(socket.path)
    #expect(reports == session.entries.map(\.report))
    #expect(reports.first?.contains("HTTP 500 · CLI 24") == true)
    #expect(!reports.joined().contains("private"))
    let second = SessionDiagnostics()
    await #expect(throws: (any Error).self) { try await second.shareWithMCP(true, state: state) }
    session.clear()
    #expect(try await readReports(socket.path) == [])
    try await session.shareWithMCP(false, state: state)
    #expect(!FileManager.default.fileExists(atPath: socket.path))
    try await second.shareWithMCP(true, state: state)
    try await second.shareWithMCP(false, state: state)
}
