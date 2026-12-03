import Foundation
import Testing
@testable import SupervisorKit

@Test func topologyUsesTheSelectedRegistryIDAndRawDocumentBodies() async throws {
    let path = "/v1/stacks/folder%2Fproject"
    let raw = "# authored\nspec: {}\n"
    let layout = #"{"schemaVersion":1,"nodes":{}}"#
    let configWrite = path + "/config/if-current?revision=f8b05161e982fd69897498dc49c6e8c32917d106b3fe9ed91623d9cc07ed6a06"
    let diagramWrite = path + "/diagram/if-current?revision=missing"
    let fixture = try WireFixture { request, _ in
        switch (request.method, request.path) {
        case ("GET", path + "/config"): .http(200, raw, mime: "text/yaml")
        case ("GET", path + "/diagram"): .http(200, layout)
        case ("PUT", configWrite), ("PUT", diagramWrite): .http(200, #"{"ok":true}"#)
        case ("POST", path + "/validate"): .http(200, #"{"status":"fail","exit_code":3}"#)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let project = SupervisorProject(id: "folder/project", path: "/tmp/example", name: "display-name")
    let files = ProjectTopologyFiles(client: SupervisorClient(endpoint: try .resolve(environment: fixture.environment)), project: project)
    #expect(try await files.config() == raw)
    #expect(try await files.diagram() == layout)
    try await files.write(.config, text: raw, expected: raw)
    try await files.write(.diagram, text: layout, expected: nil)
    #expect(try await !files.validate())
    let puts = fixture.requests.filter { $0.method == "PUT" }
    #expect(puts.map(\.body) == [Data(raw.utf8), Data(layout.utf8)])
    #expect(puts.compactMap { $0.headers["content-type"] } == ["text/yaml; charset=utf-8", "application/json; charset=utf-8"])
}

@Test func topologyTreatsOnlyTheMissingProjectLayoutAsOptional() async throws {
    let fixture = try WireFixture { _, index in
        switch index {
        case 1: .http(404, #"{"error":{"code":"not_found","message":"not found: /tmp/example/.vzctl/diagram.json"}}"#)
        case 2: .http(500, #"{"error":{"code":"internal","message":"not found: /tmp/example/.vzctl/diagram.json"}}"#)
        case 3: .http(404, #"{"error":{"code":"not_found","message":"stack not found"}}"#)
        case 4: .http(403, #"{"error":{"code":"forbidden","message":"access denied"}}"#)
        default: .http(200, "[invalid")
        }
    }
    defer { fixture.close() }
    let project = SupervisorProject(id: "test", path: "/tmp/example", name: "test")
    let files = ProjectTopologyFiles(client: SupervisorClient(endpoint: try .resolve(environment: fixture.environment)), project: project)
    #expect(try await files.diagram() == nil)
    #expect(try await files.diagram() == nil)
    await #expect(throws: SupervisorAPIError.self) { try await files.diagram() }
    await #expect(throws: SupervisorAPIError.self) { try await files.diagram() }
    await #expect(throws: SupervisorProtocolError.self) { try await files.diagram() }
}

@Test func checkedTopologyWriteNeverFallsBackAfterConflictOrOnOlderSupervisor() async throws {
    let fixture = try WireFixture { _, index in
        if index == 1 { return .http(409, #"{"error":{"code":"conflict","message":"File changed"}}"#) }
        return .http(404, #"{"error":{"code":"not_found","message":"stack sub-route"}}"#)
    }
    defer { fixture.close() }
    let project = SupervisorProject(id: "test", path: "/tmp/example", name: "test")
    let files = ProjectTopologyFiles(client: SupervisorClient(endpoint: try .resolve(environment: fixture.environment)), project: project)
    await #expect(throws: TopologyWriteError.conflict) { try await files.write(.diagram, text: "{}", expected: nil) }
    await #expect(throws: TopologyWriteError.unsupported) { try await files.write(.diagram, text: "{}", expected: nil) }
    let conflict = NativeMessage(TopologyWriteError.conflict)
    #expect(conflict.text(.deDE).contains("Topologie erneut"))
    #expect(conflict.text(.enUS).contains("Reopen the topology"))
    let unsupported = NativeMessage(TopologyWriteError.unsupported)
    #expect(unsupported.text(.deDE).contains("aktualisiere den Supervisor"))
    #expect(unsupported.text(.enUS).contains("Update the supervisor"))
    #expect(fixture.requests.map(\.path) == Array(repeating: "/v1/stacks/test/diagram/if-current?revision=missing", count: 2))
}
