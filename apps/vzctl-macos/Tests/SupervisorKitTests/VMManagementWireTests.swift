import Foundation
import Testing
@testable import SupervisorKit

private func client(_ fixture: WireFixture) throws -> SupervisorClient {
    SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
}

private func config(_ project: String, declared: Bool = true) -> String {
    let vms = declared ? #"{"host":{"revision":"r1","disk":"8G","from":"base","mounts":[]}}"# : "{}"
    return #"{"project":""# + project + #"","images":["base"],"networks":["lan"],"volumes":{"share":"./share"},"vms":"# + vms + "}"
}

private func body(_ request: WireRequest) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
}

@Test(arguments: ["east", "west"])
func runtimeVMActionsKeepOneEncodedProjectID(project: String) async throws {
    let id = project + "/host"
    let path = "/v1/vms/" + project + "%2Fhost"
    let unit = "test@x%2F.service"
    let unitPath = path + "/systemd/units/test%40x%252F.service"
    let row = #"{"name":"test@x%2F.service","active":"active","sub":"running"}"#
    let fixture = try WireFixture { req, _ in
        switch (req.method, req.path) {
        case ("GET", "/v1/stacks"): .http(200, #"{"stacks":[]}"#)
        case ("GET", path + "/mounts"): .http(200, #"{"mounts":[{"name":"log tag","source":"/data","target":"/mnt","read_only":true}]}"#)
        case ("GET", path + "/systemd"): .http(200, #"{"available":true}"#)
        case ("GET", path + "/systemd/units?type=service&all=1"): .http(200, #"{"units":["# + row + "]}")
        case ("GET", unitPath): .http(200, #"{"unit":"# + row + "}")
        case ("GET", path + "/stats"): .http(200, #"{"cpu":{"percent":1},"memory":{"used_mib":10,"total_mib":1024}}"#)
        case ("POST", path + "/check-replacement"): .http(200, #"{"vm_id":""# + id + #""}"#)
        case ("POST", "/v1/vms"), ("POST", path + "/start"), ("POST", path + "/stop"), ("POST", path + "/restart"),
             ("POST", path + "/mounts"), ("DELETE", path + "/mounts/log%20tag"), ("DELETE", path), ("PATCH", path),
             ("POST", unitPath + "/start"), ("POST", unitPath + "/stop"), ("POST", unitPath + "/restart"): .http(200, "{}")
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    var fields = VMEditFields()
    fields.from = "base"; fields.diskGib = 8; fields.cpus = 2; fields.memory = "1GiB"
    for action in [VMEditAction.create, .resources, .replace, .delete] {
        _ = try await api.editVM(action, id: id, stack: nil, fields: fields, present: action != .create)
    }
    for req in fixture.requests.filter({ $0.path == "/v1/vms" }) {
        let object = try body(req)
        #expect(object["id"] as? String == id)
        #expect(object["project"] as? String == project)
    }
    #expect(fixture.requests.filter { $0.path == "/v1/vms" }.count == 2)
    for action in [VMAction.start, .stop, .restart] {
        try await api.lifecycle(action, id: id)
        try await api.controlUnit(action, id: id, name: unit)
    }
    fields = VMEditFields(); fields.source = "/data"; fields.target = "/mnt"; fields.tag = "log tag"; fields.readOnly = true
    _ = try await api.editVM(.mount, id: id, stack: nil, fields: fields, present: true)
    #expect(try await api.mounts(id: id).first?.readOnly == true)
    _ = try await api.editVM(.unmount, id: id, stack: nil, fields: fields, present: true)
    #expect(try await api.systemdAvailable(id: id))
    #expect(try await api.units(id: id, type: "service").first?.name == unit)
    #expect(try await api.unit(id: id, name: unit).description == nil)
    #expect(try await api.stats(id: id).memory.used_mib == 10)
}

@Test(arguments: ["east", "west"])
func declarationWritesUseTheRegistryKeyAndExactVMRevision(project: String) async throws {
    let id = project + "/host"
    let selected = SupervisorProject(id: "registry/" + project, path: "/lab/" + project, name: "same")
    let route = "/v1/stacks/registry%2F" + project + "/vm-config"
    let fixture = try WireFixture { req, _ in
        switch (req.method, req.path) {
        case ("GET", route), ("PATCH", route + "/" + project + "%2Fhost"): .http(200, config(project))
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let stack = try await api.vmStack(id: id, in: selected)
    for action in [VMEditAction.resources, .replace, .delete, .mount, .unmount] {
        _ = try await api.editVM(action, id: id, stack: stack, fields: VMEditFields(), present: false)
    }
    let writes = fixture.requests.filter { $0.method == "PATCH" }
    #expect(try writes.map { try body($0)["action"] as? String } == ["resources", "replace", "delete", "mount", "unmount"])
    #expect(try writes.allSatisfy { try body($0)["revision"] as? String == "r1" })
    await #expect(throws: (any Error).self) {
        _ = try await api.editVM(.delete, id: "elsewhere/host", stack: stack, fields: VMEditFields(), present: true)
    }
    #expect(fixture.requests.count == 6)
}

@Test func failedPreflightOrWriteNeverDeletesTheExistingVM() async throws {
    let fixture = try WireFixture { req, _ in
        if req.method == "GET" { return .http(200, #"{"stacks":[]}"#) }
        return .http(200, #"{"status":"fail","exit_code":5,"errors":[{"message":"sealed image missing"}]}"#)
    }
    defer { fixture.close() }
    let api = try client(fixture)
    await #expect(throws: SupervisorAPIError.self) {
        _ = try await api.editVM(.replace, id: "private/host", stack: nil, fields: VMEditFields(), present: true)
    }
    #expect(fixture.requests.map(\.method) == ["GET","POST"])
}

@MainActor @Test(arguments: [
    ("stopped", "unavailable", ["systemd", "guest_publish"], false, false),
    ("running", "unavailable", ["systemd"], false, false),
    ("running", "ready", ["systemd"], true, false),
    ("running", "ready", ["guest_publish"], false, true),
    ("running", "ready", [], false, false),
])
func guestCapabilitiesGateDiscoveryAndSystemd(
    state: String, agent: String, caps: [String], systemd: Bool, publishers: Bool
) async throws {
    let id = "east/host"
    let path = "/v1/vms/east%2Fhost"
    let fixture = try WireFixture { req, _ in
        switch req.path {
        case "/v1/vms": .http(200, #"{"vms":[{"id":"east/host","state":""# + state + #""}]}"#)
        case "/v1/stacks": .http(200, #"{"stacks":[]}"#)
        case path: .http(200, """
            {"vm":{"id":"east/host","state":"\(state)"},"agent":{"state":"\(agent)","capabilities":\(String(decoding: try! JSONEncoder().encode(caps), as: UTF8.self))},"logs":{"journald":["app.service"]}}
            """)
        case path + "/guest-services": .http(200, #"{"services":[{"name":"publisher","kind":"iwatch"}]}"#)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let model = ProjectWindowModel(api: try client(fixture))
    defer { model.close() }
    model.start(); model.selectVM(id)
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while model.detailState != .ready && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(model.inspection?.supports("systemd") == systemd)
    #expect(model.sources.map(\.name) == (systemd ? ["app.service"] : publishers ? ["publisher"] : []))
    #expect(fixture.requests.contains { $0.path.hasSuffix("/guest-services") } == publishers)
}
