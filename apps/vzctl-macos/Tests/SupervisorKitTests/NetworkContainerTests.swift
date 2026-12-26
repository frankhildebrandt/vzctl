import Foundation
import Testing
@testable import SupervisorKit

private let blue = SupervisorProject(id: "blue-registry", path: "/lab/a", name: "same")
private let red = SupervisorProject(id: "red-registry", path: "/lab/b", name: "same")
private let blueStatus = #"{"sections":{"stack":{"data":{"project":"blue"}}}}"#
private let redStatus = #"{"sections":{"stack":{"data":{"project":"red"}}}}"#
private func client(_ fixture: WireFixture) throws -> SupervisorClient {
    SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
}

@Test func scopedNetworksKeepIdentityAndRejectOccupiedAndAmbiguousRows() async throws {
    let rows = #"""
    {"networks":[{"id":"blue/lan","project":"blue","name":"lan"},{"id":"red/lan","project":"red","name":"lan"},
      {"name":"old","project":"blue"},{"name":"old","project":"red"},
      {"id":"blue/empty","project":"blue","name":"empty"},{"name":"default"}],
     "attachments":[{"network_id":"blue/lan","vm_id":"blue/worker"},{"network":"old","vm_id":"unknown"}]}
    """#
    let fixture = try WireFixture { request, _ in
        switch (request.method, request.path) {
        case ("GET", "/v1/stacks/blue-registry/status"): .http(200, blueStatus)
        case ("GET", "/v1/stacks/red-registry/status"): .http(200, redStatus)
        case ("GET", "/v1/nets"): .http(200, rows)
        case ("GET", "/v1/nets/default"): .http(200, #"{"name":"default","cidr":"10.90.0.0/24"}"#)
        case ("DELETE", "/v1/nets/blue%2Fempty?project=blue"): .http(200, #"{"ok":true}"#)
        default: .http(404, #"{"error":{"code":"not_found"}}"#)
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let a = try await api.networkResources(project: blue)
    let b = try await api.networkResources(project: red)
    #expect(a.networks.map(\.id) == ["blue/lan", "blue/old", "blue/empty"])
    #expect(b.networks.map(\.id) == ["red/lan", "red/old"])
    #expect(a.defaultName == "default" && a.defaultCIDR == "10.90.0.0/24")
    let busy = try #require(a.networks.first)
    #expect(busy.attachments == 1 && busy.attachmentVMs == ["blue/worker"])
    #expect(b.networks.first?.attachments == 0)
    let unclear = a.networks[1]
    #expect(unclear.attachments == nil)
    await #expect(throws: (any Error).self) { try await api.deleteNetwork(busy) }
    await #expect(throws: (any Error).self) { try await api.deleteNetwork(unclear) }
    #expect(fixture.requests.allSatisfy { $0.method == "GET" })
    try await api.deleteNetwork(a.networks[2])
    #expect(fixture.requests.last?.path == "/v1/nets/blue%2Fempty?project=blue")
}

@Test func declaredAndDefaultNetworksAreNotDeletableOnTheHostPage() async throws {
    let rows = #"{"networks":[{"id":"shared","name":"shared"},{"id":"blue/lan","project":"blue","name":"lan"},{"id":"blue/bridge","project":"blue","name":"bridge","backend":"docker"},{"id":"blue/old","project":"blue","name":"old"}],"attachments":[]}"#
    let fixture = try WireFixture { request, _ in
        switch request.path {
        case "/v1/stacks": .http(200, #"{"stacks":[{"id":"blue-registry","path":"/lab/a","name":"same"}]}"#)
        case "/v1/stacks/blue-registry/vm-config":
            .http(200, #"{"project":"blue","images":[],"networks":["lan"],"declaredNetworks":["lan","bridge"],"volumes":{},"vms":{}}"#)
        case "/v1/nets": .http(200, rows)
        case "/v1/nets/default": .http(200, #"{"id":"shared","name":"shared","cidr":"10.80.0.0/24"}"#)
        default: .http(404, #"{"error":{"code":"not_found"}}"#)
        }
    }
    defer { fixture.close() }
    let all = try await client(fixture).networkResources(project: nil)
    let byID = Dictionary(uniqueKeysWithValues: all.networks.map { ($0.id, $0) })
    let shared = try #require(byID["shared"])
    let lan = try #require(byID["blue/lan"])
    let bridge = try #require(byID["blue/bridge"])
    let old = try #require(byID["blue/old"])
    #expect(shared.isDefault && !shared.canDelete && !shared.isAmbiguous)
    #expect(lan.declaredIn?.id == "blue-registry" && !lan.canDelete)
    #expect(bridge.declaredIn?.id == "blue-registry" && !bridge.canDelete)
    #expect(old.declaredIn == nil && old.canDelete)
}

@Test func emptyNetworkStoreAndMissingDefaultAreNormal() async throws {
    let fixture = try WireFixture { request, _ in .http(200, request.path == "/v1/nets" ? "[]" : "null") }
    defer { fixture.close() }
    let directory = try await client(fixture).networkResources(project: nil)
    #expect(directory.networks.isEmpty && directory.defaultName == nil)
}

@Test func stoppedDockerVMDoesNotProbeItsContextOrAnotherProject() async throws {
    let fixture = try WireFixture { request, _ in
        switch request.path {
        case "/v1/stacks/blue-registry/status": .http(200, blueStatus)
        case "/v1/stacks/red-registry/status": .http(200, redStatus)
        case "/v1/vms": .http(200, #"[{"vm_id":"blue/engine","roles":["docker"],"state":"stopped"},{"vm_id":"red/engine","roles":["docker"],"state":"running"}]"#)
        case "/v1/projects/red/containers": .http(200, #"{"summary":{"containers":[{"id":"same","names":"red-name","status":"Up 1m"}]}}"#)
        default: .http(500, #"{"error":{"code":"unexpected"}}"#)
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let a = try await api.containerResources(project: blue)
    #expect(a.host == .inactive("stopped") && a.containers.isEmpty)
    #expect(!fixture.requests.contains { $0.path.contains("/containers") })
    let b = try await api.containerResources(project: red)
    #expect(b.host == .running(vmID: "red/engine"))
    #expect(b.projectName == "red" && b.containers.first?.names == "red-name" && b.containers.first?.running == true)
    #expect(fixture.requests.allSatisfy { $0.method == "GET" && !$0.path.contains("/projects/blue/") })
}

@Test func shellHostMustBeUniqueAndContainerPrefixesUnambiguous() async throws {
    let fixture = try WireFixture { request, _ in
        switch request.path {
        case "/v1/stacks/blue-registry/status": .http(200, blueStatus)
        case "/v1/stacks/red-registry/status": .http(200, redStatus)
        case "/v1/vms": .http(200, #"[{"vm_id":"blue/a","roles":["docker"],"state":"stopped"},{"vm_id":"blue/b","roles":["docker"],"state":"running"},{"vm_id":"red/c","roles":["docker"],"state":"running"}]"#)
        case "/v1/projects/red/containers": .http(200, #"{"containers":[{"id":"0123456789ab"},{"id":"0123456789ac"}]}"#)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    await #expect(throws: (any Error).self) { try await api.containerResources(project: blue) }
    let value = try await api.containerResources(project: red)
    #expect(value.host == .running(vmID: "red/c"))
    #expect(value.container(matching: "0123456789") == nil)
    #expect(value.container(matching: "0123456789ab" + String(repeating: "1", count: 52))?.id == "0123456789ab")
    #expect(!fixture.requests.contains { $0.path == "/v1/projects/blue/containers" })
}

@Test func containerRowsCarryTheirOrigin() async throws {
    let rows = #"""
    {"summary":{"containers":[
      {"id":"a","source":"stack","builtFrom":"build/api"},
      {"id":"b","source":"compose","composeProject":"docker-compose","service":"web"},
      {"id":"c","source":"manual"},
      {"id":"d","source":"future"},
      {"id":"e"}]}}
    """#
    let fixture = try WireFixture { request, _ in
        switch request.path {
        case "/v1/stacks/red-registry/status": .http(200, redStatus)
        case "/v1/vms": .http(200, #"[{"vm_id":"red/c","roles":["docker"],"state":"running"}]"#)
        case "/v1/projects/red/containers": .http(200, rows)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let resources = try await client(fixture).containerResources(project: red)
    let containers = resources.containers
    #expect(containers.map(\.source) == [.stack, .compose, .manual, .manual, nil])
    #expect(resources.groups.map(\.origin) == [.stack, .compose("docker-compose"), .manual, .unknown])
    #expect(resources.groups[2].containers.map(\.id) == ["c", "d"])
    #expect(containers[0].builtFrom == "build/api")
    #expect(containers[1].composeProject == "docker-compose" && containers[1].service == "web")
}

@Test func dockerMutationsAndInspectUseExactScopedIDAndRunOptions() async throws {
    let fixture = try WireFixture { request, _ in
        switch (request.method, request.path) {
        case ("GET", "/v1/projects/blue/containers/abc%2Fdef"): .http(200, #"{"summary":{"inspect":{"Name":"fixture-only"}}}"#)
        case ("POST", "/v1/projects/blue/containers/abc%2Fdef/start"): .http(200, #"{"status":"ok"}"#)
        case ("POST", "/v1/projects/blue/containers"): .http(200, #"{"summary":{"container_id":"created"}}"#)
        default: .http(404, #"{"error":{"code":"not_found"}}"#)
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    #expect(try await api.inspectContainer(projectName: "blue", id: "abc/def").contains("fixture-only"))
    try await api.updateContainer(.start, projectName: "blue", id: "abc/def")
    let input = ContainerRunRequest(image: "alpine", name: "demo", env: ["X=two words"],
                                    ports: ["127.0.0.1:8000:80"], cmd: ["sh", "-c", "echo hello"])
    #expect(try await api.runContainer(input, projectName: "blue") == "created")
    let posted = try #require(fixture.requests.last)
    let fields = try #require(JSONSerialization.jsonObject(with: posted.body) as? [String: Any])
    #expect(fields["name"] as? String == "demo")
    #expect(fields["env"] as? [String] == input.env)
    #expect(fields["ports"] as? [String] == input.ports)
    #expect(fields["cmd"] as? [String] == input.cmd)
}
