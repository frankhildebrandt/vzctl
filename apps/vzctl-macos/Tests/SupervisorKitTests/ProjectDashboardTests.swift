import Foundation
import Testing
@testable import SupervisorKit

@Test(arguments: [
    #"{"networks":[{"project":"a","name":"lan"},{"project":"b","name":"lan"}]}"#,
    #"[{"project":"a","name":"lan"},{"project":"b","name":"lan"}]"#
])
func dashboardReadsHostInventoryWithoutMutating(networks: String) async throws {
    let fixture = try WireFixture { request, _ in
        switch request.path {
        case "/v1/vms":
            .http(200, #"{"vms":[{"id":"a","state":"running"},{"id":"b","state":"starting"},{"id":"c","state":"stopped"},{"id":"d","state":"unknown"}]}"#)
        case "/v1/images":
            .http(200, #"{"images":[{"alias":"a","tags":[{"tag":"v1","baked":true,"sealed":true}]},{"alias":"b"}],"catalog":[{"alias":"other","distribution":"Other","release":"1"}]}"#)
        case "/v1/nets": .http(200, networks)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let counts = await SupervisorClient(endpoint: try .resolve(environment: fixture.environment)).dashboardCounts()
    let machines = try counts.machines.get()
    #expect(machines.total == 4 && machines.active == 2)
    #expect(try counts.images.get() == 2)
    #expect(try counts.networks.get() == 2)
    #expect(fixture.requests.map(\.path).sorted() == ["/v1/images", "/v1/nets", "/v1/vms"])
    #expect(fixture.requests.allSatisfy { $0.method == "GET" })
}

@Test(arguments: ["/v1/nets", "/v1/images"])
func dashboardFailureLeavesIndependentKnownZeroVisible(failed: String) async throws {
    let fixture = try WireFixture { request, _ in
        if request.path == failed { return .http(403, "{}") }
        if request.path == "/v1/images" { return .http(200, #"{"images":[],"catalog":[]}"#) }
        return .http(200, "[]")
    }
    defer { fixture.close() }
    let counts = await SupervisorClient(endpoint: try .resolve(environment: fixture.environment)).dashboardCounts()
    #expect(try counts.machines.get().total == 0)
    if failed == "/v1/nets" {
        #expect(throws: SupervisorAPIError.self) { try counts.networks.get() }
        #expect(try counts.images.get() == 0)
    } else {
        #expect(try counts.networks.get() == 0)
        #expect(throws: SupervisorAPIError.self) { try counts.images.get() }
    }
}

@Test func dashboardOrdersTheFiveNewestIncludingLocalVisitsAndOlderRegistryRows() throws {
    let registry = (0...6).map { index in
        SupervisorProject(id: String(index), path: "/p/\(index)", name: "shared",
                          openedAt: index == 0 ? nil : "2026-01-0\(index)T18:00:00Z")
    }
    let localDate = try Date("2026-01-07T04:30:00Z", strategy: .iso8601)
    let recent = RecentDashboardProject.latest(registry, localOpenedAt: ["/p/0": localDate,
                                                                         "/p/6": .distantPast,
                                                                         "/unregistered": .distantFuture])
    #expect(recent.map(\.id) == ["0","6","5","4","3"])
    #expect(recent.first?.openedAt == localDate)
    #expect(recent[1].openedAt == (try Date("2026-01-06T18:00:00Z", strategy: .iso8601)))
    #expect(RecentDashboardProject.latest([], localOpenedAt: [:]).isEmpty)
    let legacy = try JSONDecoder().decode(SupervisorProject.self, from: Data(#"{"id":"x","path":"/a","name":"A"}"#.utf8))
    #expect(legacy.openedAt == nil)
    #expect(legacy == SupervisorProject(id: "x", path: "/a", name: "A", openedAt: "2026-01-01T10:00:00Z"))
}

@Test func forgettingChecksCanonicalIdentityAndTouchesOnlyTheRegistry() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let config = folder.appendingPathComponent("hypernetwork.config.yaml")
    let yaml = Data("spec: {}\n".utf8)
    try yaml.write(to: config)
    let project = SupervisorProject(id: "custom/id", path: folder.path, name: "duplicate")
    let current = try JSONEncoder().encode(["path":folder.path,"id":project.id,"name":project.name])
    let fixture = try WireFixture { request, _ in
        guard request.path == "/v1/stacks/custom%2Fid" else { return .http(400, "{}") }
        switch request.method {
        case "GET": return .http(200, String(decoding: current, as: UTF8.self))
        case "DELETE": return .http(204, "")
        default: return .http(405, "{}")
        }
    }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    try await client.forgetProject(project)
    #expect(fixture.requests.map(\.method) == ["GET","DELETE"])
    #expect(try Data(contentsOf: config) == yaml)
}

@Test(arguments: [404, 403, 200])
func forgettingHandlesDisappearedDeniedAndReplacedRegistrations(status: Int) async throws {
    let fixture = try WireFixture { _, _ in
        .http(status, status == 200 ? #"{"id":"duplicate","path":"/different","name":"same"}"# : "{}")
    }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let selected = SupervisorProject(id: "duplicate", path: "/old", name: "same")
    switch status {
    case 404: try await client.forgetProject(selected)
    case 403: await #expect(throws: SupervisorAPIError.self) { try await client.forgetProject(selected) }
    default: await #expect(throws: ProjectForgetError.self) { try await client.forgetProject(selected) }
    }
    #expect(fixture.requests.map(\.method) == ["GET"])
}
