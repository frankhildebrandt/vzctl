import Foundation
import Testing
@testable import SupervisorKit

@Test func dashboardShowsCriticalHostCauseAfterFourIngressWarningsInBothLanguages() async throws {
    let url = try #require(Bundle.module.url(forResource: "picker-project-health", withExtension: "json", subdirectory: "Fixtures"))
    let health = try String(contentsOf: url, encoding: .utf8)
    let fixture = try WireFixture { request, _ in
        guard request.path == "/v1/stacks/picker-project/status" else { return .http(404, "{}") }
        return .http(200, #"{"sections":{"health":{"ok":false,"data":\#(health)}}}"#)
    }
    defer { fixture.close() }
    let client = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let status = try await client.stackStatus("picker-project")
    let report = try #require(status.health)
    #expect(report.dashboardWarning(.deDE) == "Kritisch · Host-DNS-Prüfung fehlgeschlagen")
    #expect(report.dashboardWarning(.enUS) == "Critical · Host DNS check failed")
    #expect(report.warnings?.last?.displayMessage(.deDE) == "Host-DNS-Prüfung fehlgeschlagen")
}

@Test(arguments: [
    ("degraded", #"[{"severity":"degraded","code":"DNS_HOST_PROBE_FAIL","message":"probe checkout-http failed"}]"#,
     "Eingeschränkt · probe checkout-http failed", "Degraded · probe checkout-http failed"),
    ("critical", #"[{"severity":"critical","code":"NEW_CODE","message":"picker-project/web agent unavailable"}]"#,
     "Kritisch · picker-project/web agent unavailable", "Critical · picker-project/web agent unavailable"),
    ("critical", #"[{"message":"router unavailable"}]"#, "Kritisch · router unavailable", "Critical · router unavailable"),
    ("critical", #"[{"severity":"degraded","message":"lower priority"}]"#, "Kritischer Dienstzustand", "Critical service health"),
    ("critical", #"[{"message":"one"},{"message":"another"}]"#, "Kritischer Dienstzustand", "Critical service health"),
    ("degraded", "null", "Dienstzustand eingeschränkt", "Degraded service health"),
    ("ok", "[]", nil, nil),
])
func dashboardPreservesProbeAndVMNamesAndHandlesLegacyAndStoppedStacks(
    health: String, warnings: String, german: String?, english: String?
) throws {
    let checks = health == "ok" ? "skipped" : "evaluated"
    let json = #"{"summary":{"health":"\#(health)","checks":"\#(checks)"},"warnings":\#(warnings)}"#
    let report = try JSONDecoder().decode(StackStatus.Health.self, from: Data(json.utf8))
    #expect(report.dashboardWarning(.deDE) == german)
    #expect(report.dashboardWarning(.enUS) == english)
}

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
