import Foundation
import Testing
@testable import SupervisorKit

private func client(_ fixture: WireFixture) throws -> SupervisorClient {
    SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
}

private func config(_ project: String, declared: Bool = true, command: String = "stack.vm.config") -> String {
    let vms = declared ? #"{"host":{"revision":"r1","disk":"8G","from":"base","mounts":[]}}"# : "{}"
    return """
        {"command":"\(command)","status":"ok","exit_code":0,"project":"\(project)","images":["base"],"networks":["lan"],"volumes":{"share":"./share"},"vms":\(vms)}
        """
}

private func preflight(_ id: String) -> WireReply {
    .http(200, #"{"command":"vm.check-create","status":"ok","exit_code":0,"vm_id":"\#(id)"}"#)
}

private func body(_ request: WireRequest) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
}

private func vmReply(_ command: String, _ id: String, _ fields: [String: Any] = [:],
                     status: String = "ok", warnings: [String] = [], instance: String = "old") -> WireReply {
    let vm = fields.merging(["id": id]) { _, id in id }
    let reply: [String: Any] = ["command": command, "status": status, "exit_code": 0, "vm": vm,
                                "warnings": warnings, "identity": ["instance_id": instance]]
    return .http(200, String(decoding: try! JSONSerialization.data(withJSONObject: reply), as: UTF8.self))
}

private func stopReceipt(_ id: String, pid: pid_t = .max, start: UInt64 = 1234, instance: String = "old") -> WireReply {
    vmReply("vm.stop-for-replacement", id, ["state": "stopping", "pid": pid, "helper_start_us": start], instance: instance)
}

@Test(arguments: ["east", "west"])
func graphicsSettingsAndDisplayUseTheExactProjectVM(project: String) async throws {
    let id = project + "/host"
    let path = "/v1/vms/" + project + "%2Fhost"
    let declaration = "/v1/stacks/registry/vm-config"
    let fixture = try WireFixture { req, _ in
        switch (req.method, req.path) {
        case ("GET", declaration):
            .http(200, config(project).replacingOccurrences(of: #""mounts":[]"#, with: #""mounts":[],"graphics":true"#))
        case ("PATCH", declaration + "/" + project + "%2Fhost"):
            .http(200, config(project, command: "stack.vm.edit"))
        case ("PATCH", path):
            .http(200, #"{"restart_required":true}"#)
        case ("GET", path):
            vmReply("vm.inspect", id, ["state": "running", "graphics": true, "resources": ["graphics": false]])
        case ("POST", path + "/display"):
            .http(200, #"{"opened":true,"vm_id":"\#(id)"}"#)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let stack = try await api.vmConfiguration(SupervisorProject(id: "registry", path: "/lab", name: project))
    #expect(stack.config.vms["host"]?.graphics == true)
    var fields = VMEditFields()
    fields.cpus = 2
    fields.memory = "4Gi"
    fields.graphics = false
    _ = try await api.editVM(.resources, id: id, stack: stack, fields: fields, present: true)
    let writes = fixture.requests.filter { $0.method == "PATCH" }
    #expect(writes.map(\.path) == [declaration + "/" + project + "%2Fhost", path])
    #expect(try writes.allSatisfy { try body($0)["graphics"] as? Bool == false })
    let inspection = try await api.inspectVM(id)
    #expect(inspection.vm.graphics)
    #expect(!inspection.configuredGraphics)
    try await api.openDisplay(id: id)
    #expect(fixture.requests.filter { $0.method == "POST" }.map(\.path) == [path + "/display"])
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
        case ("POST", path + "/check-replacement"): preflight(id)
        case ("GET", path): vmReply("vm.inspect", id, ["state": "stopped", "pid": NSNull()])
        case ("POST", path + "/delete-for-replacement"): vmReply("vm.delete-for-replacement", id, ["deleted": true])
        case ("POST", "/v1/vms"): vmReply("vm.create", id)
        case ("DELETE", path + "/instance?instance_id=old"), ("POST", path + "/start"), ("POST", path + "/stop"), ("POST", path + "/restart"),
             ("POST", path + "/mounts"), ("DELETE", path + "/mounts/log%20tag"), ("PATCH", path),
             ("POST", unitPath + "/start"), ("POST", unitPath + "/stop"), ("POST", unitPath + "/restart"): .http(200, "{}")
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    var fields = VMEditFields()
    fields.from = "base"; fields.diskGib = 8; fields.cpus = 2; fields.memory = "1GiB"
    for action in [VMEditAction.create, .resources, .replace, .delete] {
        _ = try await api.editVM(action, id: id, stack: nil, fields: fields, present: action != .create, expectedInstanceID: "old")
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
    _ = try await api.editVM(.unmount, id: id, stack: nil, fields: fields, present: true, expectedInstanceID: "old")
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
        case ("GET", route): .http(200, config(project))
        case ("GET", "/v1/vms"): .http(200, #"{"vms":[]}"#)
        case ("PATCH", route + "/" + project + "%2Fhost"): .http(200, config(project, command: "stack.vm.edit"))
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
    #expect(fixture.requests.filter { $0.method == "GET" }.map(\.path) == [route, "/v1/vms", "/v1/vms"])
}

private let removals: [VMRemovalConfirmation.Action] = [.delete, .unmount(tag: "share", target: "/mnt")]

@Test(arguments: [404, 200])
func deletionNeverFallsBackToTheNameAfterAnUnsupportedRouteOrChangedInstance(status: Int) async throws {
    let vm = "/v1/vms/lab%2Fhost"
    let instance = "old+id/&force=1"
    let guarded = vm + "/instance?instance_id=old%2Bid%2F%26force%3D1"
    let fixture = try WireFixture { request, _ in
        switch (request.method, request.path) {
        case ("GET", "/v1/stacks"): .http(200, #"{"stacks":[]}"#)
        case ("GET", vm): vmReply("vm.inspect", "lab/host", ["state": "stopped"], instance: instance)
        case ("DELETE", guarded):
            .http(status, status == 404 ? "{}" : #"{"command":"vm.delete","status":"fail","exit_code":3}"#)
        default: .http(500, "{}")
        }
    }
    defer { fixture.close() }
    let confirmation = VMRemovalConfirmation(action: .delete, stack: nil, inspection: VMInspection(
        vm: ProjectVM(id: "lab/host", state: "stopped"), instanceID: instance))
    let error = await #expect(throws: SupervisorAPIError.self) { try await confirmation.submit(using: client(fixture)) }
    #expect(error?.status == status)
    #expect(fixture.requests.filter { $0.method == "DELETE" }.map(\.path) == [guarded])
}

@Test(arguments: [nil, "", " ", "--force", "old\0new"] as [String?])
func deletionWithoutAValidInstanceIDKeepsTheDeclarationAndBundle(instance: String?) async throws {
    let fixture = try WireFixture { _, _ in .http(200, config("lab")) }
    defer { fixture.close() }
    let api = try client(fixture)
    let stack = try await api.vmConfiguration(SupervisorProject(id: "reg", path: "/p", name: "lab"))
    let inspection = VMInspection(vm: ProjectVM(id: "lab/host", state: "stopped"), instanceID: instance)
    let confirmation = VMRemovalConfirmation(action: .delete, stack: stack, inspection: inspection)
    await #expect(throws: NativeMessage.self) { try await confirmation.submit(using: api) }
    #expect(fixture.requests.map(\.method) == ["GET"])
}

@Test(arguments: removals)
func removalKeepsTheOriginalRevisionWhileTheSheetIsOpen(action: VMRemovalConfirmation.Action) async throws {
    let registry = SupervisorProject(id: "reg", path: "/p", name: "lab")
    let route = "/v1/stacks/reg/vm-config"
    let fixture = try WireFixture { request, read in
        switch (request.method, request.path) {
        case ("GET", route): .http(200, config("lab").replacingOccurrences(of: "r1", with: "r\(read)"))
        case ("GET", "/v1/vms"): .http(200, #"{"vms":[]}"#)
        case ("PATCH", route + "/lab%2Fhost"): .http(409, #"{"error":{"code":"conflict"}}"#)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    var stack = try await api.vmConfiguration(registry)
    let inspection = VMInspection(vm: ProjectVM(id: "lab/host", state: "missing", present: false))
    let confirmation = VMRemovalConfirmation(action: action, stack: stack, inspection: inspection)
    stack = try await api.vmConfiguration(registry)
    #expect(stack.config.vms["host"]?.revision == "r2")
    let error = await #expect(throws: SupervisorAPIError.self) { try await confirmation.submit(using: api) }
    #expect(error?.status == 409)
    let writes = fixture.requests.filter { $0.method != "GET" }
    #expect(writes.map(\.method) == ["PATCH"])
    let patch = try body(#require(writes.first))
    #expect(patch["revision"] as? String == "r1")
}

@Test(arguments: removals, [false, true])
func removalChecksTheConfirmedInstanceBeforeAndAfterEditingTheDeclaration(action: VMRemovalConfirmation.Action, changedAfterWrite: Bool) async throws {
    let vm = "/v1/vms/lab%2Fhost"
    let route = "/v1/stacks/reg/vm-config"
    let fixture = try WireFixture { request, read in
        switch (request.method, request.path) {
        case ("GET", route): .http(200, config("lab"))
        case ("GET", vm):
            vmReply("vm.inspect", "lab/host", ["state": "stopped"], instance: changedAfterWrite && read == 1 ? "old" : "new")
        case ("GET", vm + "/mounts"):
            .http(200, #"{"mounts":[{"name":"share","source":"/data","target":"/mnt","read_only":true}]}"#)
        case ("PATCH", route + "/lab%2Fhost"): .http(200, config("lab", command: "stack.vm.edit"))
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let stack = try await api.vmConfiguration(SupervisorProject(id: "reg", path: "/p", name: "lab"))
    let inspection = VMInspection(vm: ProjectVM(id: "lab/host", state: "stopped"), instanceID: "old")
    let confirmation = VMRemovalConfirmation(action: action, stack: stack, inspection: inspection)
    await #expect(throws: NativeMessage.self) { try await confirmation.submit(using: api) }
    let writes = fixture.requests.filter { $0.method != "GET" }
    #expect(writes.map(\.method) == (changedAfterWrite ? ["PATCH"] : []))
    for write in writes { #expect(try body(write)["revision"] as? String == "r1") }
}

@Test(arguments: [#"{"vms":[{"id":"lab/host","state":"stopped"}]}"#, "[]"])
func declarationOnlyRemovalNeedsProofTheBundleIsStillAbsent(inventory: String) async throws {
    let fixture = try WireFixture { request, _ in
        switch request.path {
        case "/v1/stacks/reg/vm-config": .http(200, config("lab"))
        case "/v1/vms": .http(200, inventory)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let stack = try await api.vmConfiguration(SupervisorProject(id: "reg", path: "/p", name: "lab"))
    await #expect(throws: NativeMessage.self) {
        _ = try await api.editVM(.delete, id: "lab/host", stack: stack, fields: VMEditFields(), present: false)
    }
    #expect(fixture.requests.allSatisfy { $0.method == "GET" })
}

@Test(arguments: [false, true])
func unmountRefusesARetargetedTagBeforeAnyWrite(declared: Bool) async throws {
    let id = declared ? "lab/host" : "host"
    let vm = "/v1/vms/" + SupervisorClient.segment(id)
    let fixture = try WireFixture { request, _ in
        switch request.path {
        case "/v1/stacks/reg/vm-config": .http(200, config("lab"))
        case vm: vmReply("vm.inspect", id, ["state": "running"])
        case vm + "/mounts": .http(200, #"{"mounts":[{"name":"share","source":"/data","target":"/other","read_only":true}]}"#)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let stack = declared ? try await api.vmConfiguration(SupervisorProject(id: "reg", path: "/p", name: "lab")) : nil
    var fields = VMEditFields()
    fields.tag = "share"; fields.target = "/mnt"
    await #expect(throws: NativeMessage.self) {
        _ = try await api.editVM(.unmount, id: id, stack: stack, fields: fields, present: true, expectedInstanceID: "old")
    }
    #expect(fixture.requests.last?.path == vm + "/mounts")
    #expect(fixture.requests.allSatisfy { $0.method == "GET" })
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

@Test(arguments: [false, true], [false, true])
func replacementChecksCurrentStateAfterPreflight(declared: Bool, running: Bool) async throws {
    let id = declared ? "east/host" : "host"
    let path = "/v1/vms/" + SupervisorClient.segment(id)
    let configRoute = "/v1/stacks/registry%2Feast/vm-config"
    let fixture = try WireFixture { req, occurrence in
        switch (req.method, req.path) {
        case ("GET", configRoute): .http(200, config("east"))
        case ("PATCH", configRoute + "/east%2Fhost"): .http(200, config("east", command: "stack.vm.edit"))
        case ("POST", path + "/check-replacement"): preflight(id)
        case ("GET", path) where running && occurrence == 1:
            // Guest-agent warnings are common on a running VM with a known helper.
            vmReply("vm.inspect", id, ["state": "running", "pid": Int32.max, "helper_start_us": 1234],
                    status: "warn", warnings: ["agent unavailable"])
        case ("GET", path): vmReply("vm.inspect", id, ["state": "stopped", "pid": NSNull()])
        case ("POST", path + "/stop-for-replacement"): stopReceipt(id)
        case ("POST", path + "/delete-for-replacement"): vmReply("vm.delete-for-replacement", id, ["deleted": true])
        case ("POST", "/v1/vms"): vmReply("vm.create", id)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let registry = SupervisorProject(id: "registry/east", path: "/lab/east", name: "east")
    let stack = declared ? try await api.vmConfiguration(registry) : nil
    var fields = VMEditFields()
    fields.from = "base"; fields.memory = "1GiB"; fields.cpus = 3
    if declared { fields.disk = "8G" } else { fields.diskGib = 8 }
    _ = try await api.editVM(.replace, id: id, stack: stack, fields: fields, present: true, expectedInstanceID: "old")

    var expected = declared ? ["GET " + configRoute, "PATCH " + configRoute + "/east%2Fhost"] : ["POST " + path + "/check-replacement"]
    expected += ["GET " + path]
    if running { expected += ["POST " + path + "/stop-for-replacement", "GET " + path] }
    expected += ["POST " + path + "/delete-for-replacement"]
    if !declared { expected += ["POST /v1/vms"] }
    #expect(fixture.requests.map { $0.method + " " + $0.path } == expected)
    let guarded = try #require(fixture.requests.first { $0.path.hasSuffix("/delete-for-replacement") })
    #expect(try body(guarded)["instance_id"] as? String == "old")
    let input = try body(fixture.requests[declared ? 1 : 0])
    #expect(input["from"] as? String == "base" && input["cpus"] as? Int == 3 && input["memory"] as? String == "1GiB")
    if declared { #expect(input["revision"] as? String == "r1") }
}

@Test(arguments: ["conflict", "foreign", "absent", "unconfirmed"])
func replacementRequiresMatchingDeclarationWrite(failure: String) async throws {
    let fixture = try WireFixture { req, _ in
        if req.method == "GET" { return .http(200, config("east")) }
        if failure == "conflict" { return .http(409, "{}") }
        return .http(200, config(failure == "foreign" ? "west" : "east", declared: failure != "absent",
                                 command: failure == "unconfirmed" ? "stack.vm.config" : "stack.vm.edit"))
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let stack = try await api.vmConfiguration(SupervisorProject(id: "registry", path: "/lab/east", name: "east"))
    await #expect(throws: (any Error).self) {
        _ = try await api.editVM(.replace, id: "east/host", stack: stack, fields: VMEditFields(), present: true)
    }
    #expect(fixture.requests.map(\.path) == ["/v1/stacks/registry/vm-config", "/v1/stacks/registry/vm-config/east%2Fhost"])
}

@Test func declaredReplacementReportsSavedYAMLIfStopFails() async throws {
    let route = "/v1/stacks/registry/vm-config"
    let vm = "/v1/vms/east%2Fhost"
    let fixture = try WireFixture { req, _ in
        switch (req.method, req.path) {
        case ("GET", route): .http(200, config("east"))
        case ("PATCH", route + "/east%2Fhost"): .http(200, config("east", command: "stack.vm.edit"))
        case ("GET", vm): vmReply("vm.inspect", "east/host", ["state": "running", "pid": Int32.max, "helper_start_us": 1234])
        case ("POST", vm + "/stop-for-replacement"): .http(504, "{}")
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let stack = try await api.vmConfiguration(SupervisorProject(id: "registry", path: "/lab/east", name: "east"))
    do {
        _ = try await api.editVM(.replace, id: "east/host", stack: stack, fields: VMEditFields(), present: true, expectedInstanceID: "old")
        Issue.record("Expected the stop timeout to end replacement")
    } catch let error as NativeMessage {
        #expect(error.text(.deDE).contains("hypernetwork.config.yaml wurde gespeichert"))
    }
    #expect(fixture.requests.map(\.method) == ["GET", "PATCH", "GET", "POST"])
    #expect(fixture.requests.last?.path == vm + "/stop-for-replacement")
}

private struct FailedReplacementStep: Sendable, CustomTestStringConvertible {
    let index: Int
    let testDescription: String
    let reply: WireReply
    init(_ index: Int, _ reason: String, _ reply: WireReply) { self.index = index; testDescription = reason; self.reply = reply }
}

@Test(arguments: [
    FailedReplacementStep(0, "wrong preflight ID", preflight("other/host")),
    FailedReplacementStep(0, "unconfirmed preflight", .http(200, #"{"vm_id":"host"}"#)),
    FailedReplacementStep(1, "stale editor", vmReply("vm.inspect", "host", ["state": "running", "pid": 42], instance: "new")),
    FailedReplacementStep(1, "starting helper", vmReply("vm.inspect", "host", ["state": "starting", "pid": 42])),
    FailedReplacementStep(1, "older inspect without helper identity", vmReply("vm.inspect", "host", ["state": "running", "pid": 42])),
    FailedReplacementStep(1, "missing PID field", vmReply("vm.inspect", "host", ["state": "stopped"])),
    FailedReplacementStep(1, "worker fallback", vmReply("vm.inspect", "host", ["state": "stopped", "pid": NSNull()],
                                                         status: "warn", warnings: ["supervisor unavailable"])),
    FailedReplacementStep(2, "stop connection lost", .close),
    FailedReplacementStep(2, "stop timeout", .http(200, #"{"status":"fail","exit_code":1,"message":"stop timed out"}"#)),
    FailedReplacementStep(2, "empty success", .http(204, "")),
    FailedReplacementStep(2, "queued stop", .http(202, #"{"jobId":"job"}"#)),
    FailedReplacementStep(2, "unguarded receipt", vmReply("vm.stop", "host", ["state": "stopped"])),
    FailedReplacementStep(2, "incomplete stop receipt", vmReply("vm.stop-for-replacement", "host",
                                                                 ["pid": Int32.max, "helper_start_us": 1234])),
    FailedReplacementStep(2, "unrelated stop", stopReceipt("other/host")),
    FailedReplacementStep(2, "instance conflict", .http(409, "{}")),
    FailedReplacementStep(2, "wrong instance in receipt", stopReceipt("host", instance: "new")),
    FailedReplacementStep(2, "wrong helper PID in receipt", stopReceipt("host", pid: 73)),
    FailedReplacementStep(2, "reused PID in receipt", stopReceipt("host", start: 5678)),
    FailedReplacementStep(3, "lost verification", .close),
    FailedReplacementStep(3, "helper restarted", vmReply("vm.inspect", "host", ["state": "running", "pid": 77])),
    FailedReplacementStep(3, "helper still present", vmReply("vm.inspect", "host", ["state": "stopped", "pid": 42])),
    FailedReplacementStep(3, "bundle replaced", vmReply("vm.inspect", "host", ["state": "stopped", "pid": NSNull()], instance: "new")),
    FailedReplacementStep(4, "old supervisor", .http(404, "{}")),
    FailedReplacementStep(4, "restarted or replaced before deletion", .http(409, "{}")),
    FailedReplacementStep(4, "wrong generation in receipt", vmReply("vm.delete-for-replacement", "host", ["deleted": true], instance: "new")),
    FailedReplacementStep(4, "ambiguous delete", .http(200, "{}")),
])
private func replacementEndsAtFirstUnconfirmedStep(_ failure: FailedReplacementStep) async throws {
    let path = "/v1/vms/host"
    let steps: [(String, String, WireReply)] = [
        ("POST", path + "/check-replacement", preflight("host")),
        ("GET", path, vmReply("vm.inspect", "host", ["state": "running", "pid": Int32.max, "helper_start_us": 1234])),
        ("POST", path + "/stop-for-replacement", stopReceipt("host")),
        ("GET", path, vmReply("vm.inspect", "host", ["state": "stopped", "pid": NSNull()])),
        ("POST", path + "/delete-for-replacement", vmReply("vm.delete-for-replacement", "host", ["deleted": true])),
    ]
    let fixture = try WireFixture { req, occurrence in
        let index = req.method == "GET" && occurrence == 2 ? 3 : steps.firstIndex { $0.0 == req.method && $0.1 == req.path }
        guard let index else { return .http(404, "{}") }
        return index == failure.index ? failure.reply : steps[index].2
    }
    defer { fixture.close() }
    let api = try client(fixture)
    await #expect(throws: (any Error).self) {
        _ = try await api.editVM(.replace, id: "host", stack: nil, fields: VMEditFields(), present: true, expectedInstanceID: "old")
    }
    #expect(fixture.requests.map { $0.method + " " + $0.path } == steps.prefix(failure.index + 1).map { $0.0 + " " + $0.1 })
}

@Test func replacementRequiresTheInstanceShownInTheEditor() async throws {
    let fixture = try WireFixture { req, _ in
        if req.path.hasSuffix("/check-replacement") { return preflight("host") }
        return vmReply("vm.inspect", "host", ["state": "running", "pid": Int32.max], instance: "new")
    }
    defer { fixture.close() }
    let api = try client(fixture)
    await #expect(throws: NativeMessage.self) {
        _ = try await api.editVM(.replace, id: "host", stack: nil, fields: VMEditFields(), present: true)
    }
    #expect(fixture.requests.map(\.path) == ["/v1/vms/host/check-replacement", "/v1/vms/host"])
}

@Test func replacementRequiresGuardedStopSupport() async throws {
    let helper = Process()
    helper.executableURL = URL(fileURLWithPath: "/bin/sleep")
    helper.arguments = ["30"]
    try helper.run()
    defer { if helper.isRunning { helper.terminate() }; helper.waitUntilExit() }
    let path = "/v1/vms/host"
    let fixture = try WireFixture { req, _ in
        if req.path.hasSuffix("/check-replacement") { return preflight("host") }
        if req.method == "GET" {
            return vmReply("vm.inspect", "host", ["state": "running", "pid": helper.processIdentifier, "helper_start_us": 1234])
        }
        return .http(404, "{}")
    }
    defer { fixture.close() }
    let api = try client(fixture)
    await #expect(throws: (any Error).self) {
        _ = try await api.editVM(.replace, id: "host", stack: nil, fields: VMEditFields(), present: true, expectedInstanceID: "old")
    }
    #expect(fixture.requests.map(\.path) == [path + "/check-replacement", path, path + "/stop-for-replacement"])
    let stop = try body(#require(fixture.requests.last))
    #expect(stop["instance_id"] as? String == "old")
    #expect(stop["pid"] as? Int32 == helper.processIdentifier)
    #expect(stop["helper_start_us"] as? Int == 1234)
    #expect(helper.isRunning)
}

@Test func replacementWaitsForAnUntrackedHelperToExit() async throws {
    let helper = Process()
    helper.executableURL = URL(fileURLWithPath: "/bin/sleep")
    helper.arguments = ["10"]
    try helper.run()
    defer { if helper.isRunning { helper.terminate() }; helper.waitUntilExit() }
    let fixture = try WireFixture { req, occurrence in
        switch (req.method, req.path) {
        case ("POST", "/v1/vms/host/check-replacement"): preflight("host")
        // The first inspect after process exit can precede the termination callback.
        case ("GET", "/v1/vms/host") where occurrence <= 2:
            vmReply("vm.inspect", "host", ["state": "running", "pid": helper.processIdentifier, "helper_start_us": 1234])
        case ("POST", "/v1/vms/host/stop-for-replacement"): stopReceipt("host", pid: helper.processIdentifier)
        case ("GET", "/v1/vms/host"): vmReply("vm.inspect", "host", ["state": "stopped", "pid": NSNull()])
        case ("POST", "/v1/vms/host/delete-for-replacement"): vmReply("vm.delete-for-replacement", "host", ["deleted": true])
        case ("POST", "/v1/vms"): vmReply("vm.create", "host")
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    async let replacement = api.editVM(.replace, id: "host", stack: nil, fields: VMEditFields(), present: true, expectedInstanceID: "old")
    let deadline = ContinuousClock.now + .seconds(3)
    while !fixture.requests.contains(where: { $0.path.hasSuffix("/stop-for-replacement") }) {
        try #require(ContinuousClock.now < deadline)
        try await Task.sleep(for: .milliseconds(10))
    }
    // The supervisor can already say "stopped" after signalling a helper it did not launch.
    try await Task.sleep(for: .milliseconds(200))
    #expect(helper.isRunning)
    #expect(!fixture.requests.contains { $0.path.hasSuffix("/delete-for-replacement") })
    helper.terminate()
    _ = try await replacement
    #expect(fixture.requests.contains { $0.path.hasSuffix("/delete-for-replacement") })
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
    let expected = systemd ? ["app.service"] : publishers ? ["publisher"] : []
    // Publisher discovery may finish after the detail itself is ready.
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while (model.detailState != .ready || model.sources.map(\.name) != expected) && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(model.inspection?.supports("systemd") == systemd)
    #expect(model.sources.map(\.name) == expected)
    #expect(fixture.requests.contains { $0.path.hasSuffix("/guest-services") } == publishers)
}

@Test func anUnreadableProjectOnlyBlocksVMsWithoutAMatch() async throws {
    let fixture = try WireFixture { req, _ in
        switch req.path {
        case "/v1/stacks": .http(200, #"{"stacks":[{"id":"gone","path":"/gone","name":"gone"},{"id":"registry","path":"/lab/east","name":"east"}]}"#)
        case "/v1/stacks/registry/vm-config": .http(200, config("east"))
        default: .http(500, #"{"error":{"message":"config missing"}}"#)
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    #expect(try await api.vmStack(id: "east/host", in: nil)?.registry.id == "registry")
    await #expect(throws: SupervisorAPIError.self) { _ = try await api.vmStack(id: "west/host", in: nil) }
}
