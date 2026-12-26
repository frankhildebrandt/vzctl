import Foundation
import Synchronization
import Testing
@testable import SupervisorKit

private func client(_ fixture: WireFixture) throws -> SupervisorClient {
    SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
}

private let status = #"""
{"apiVersion":"vzctl.dev/v1","command":"docker.default.status","exit_code":0,"status":"ok","summary":{
 "vmId":"default/docker","state":"running","enabled":true,"image":"ubuntu-latest","idleStop":"30m",
 "idleStopAt":"2026-12-05T16:50:07Z","activity":{"lastUsed":"2026-12-05T16:20:07Z"},
 "maintenance":{"lastPrune":"2026-12-05T16:00:53Z","lastTrim":"2026-12-05T16:00:53Z",
  "lastRun":{"actions":["prune","trim"],"at":"2026-12-05T16:00:53Z","dryRun":false,"keptBecause":"used recently",
   "reclaimed":{"dockerBytes":1573000000,"hostBytes":2544750592},"skipped":null,"vmId":"default/docker"}},
 "resources":{"active":{"cpus":2,"disk":"70G","memory":"5GiB"},
  "configured":{"cpus":"auto","disk":"80G","memory":"auto"},
  "memoryOpen":"3GiB",
  "learned":{"cpus":2,"disk":"80G","memory":"6GiB","reasons":["disk: 80% full"]}},
 "controller":{"lastAttemptAt":1765000000,"lastStatus":{"state":"Degraded","reason":"MaintainFailed"}}}}
"""#

private let config = #"""
{"apiVersion":"vzctl.dev/v1","command":"docker.default.config.show","exit_code":0,"status":"ok","summary":{
 "exists":true,"path":"/state/config/default-docker.yaml","overrides":{"prune":{"every":"12h"}},
 "settings":{"autosize":{"cpus":[2,6],"disk":["40G","200G"],"memory":["2GiB","12GiB"]},"cpus":"auto","disk":"auto",
  "enabled":true,"idleStop":"30m","image":"ubuntu-latest","memory":"auto",
  "prune":{"buildCacheAfter":"168h","every":"12h","stoppedContainersAfter":"24h"},"trim":"afterPrune"}}}
"""#

@Test func statusDecodesSizesHousekeepingAndTheControllersLastRun() async throws {
    let fixture = try WireFixture { request, _ in
        request.path == "/v1/docker/default" ? .http(200, status) : .http(404, #"{"error":{"code":"not_found"}}"#)
    }
    defer { fixture.close() }
    let value = try await client(fixture).defaultDockerStatus()
    #expect(value.isRunning && value.exists && value.enabled)
    #expect(value.resources.active?.memory == "5GiB" && value.resources.active?.cpus == "2")
    #expect(value.resources.configured.cpus == "auto" && value.resources.configured.disk == "80G")
    #expect(value.resources.learned?.reasons == ["disk: 80% full"])
    #expect(value.resources.memoryOpen == "3GiB")
    #expect(value.maintenance.lastRun?.reclaimed?.hostBytes == 2_544_750_592)
    #expect(value.maintenance.lastRun?.keptBecause == "used recently")
    #expect(value.idleStopAt == "2026-12-05T16:50:07Z")
    #expect(value.controller?.lastStatus?.state == "Degraded" && value.controller?.lastStatus?.reason == "MaintainFailed")
}

@Test func savingWritesOnlyChangedFieldsIntoTheFilesOverrides() async throws {
    let fixture = try WireFixture { request, _ in
        switch (request.method, request.path) {
        case ("GET", "/v1/docker/default/config"), ("PUT", "/v1/docker/default/config"): .http(200, config)
        default: .http(404, #"{"error":{"code":"not_found"}}"#)
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let original = try await api.defaultDockerSettings()
    #expect(original.autosize.cpus == .init(min: "2", max: "6") && original.autosize.disk.max == "200G")
    var edited = original
    edited.cpus = "4"
    edited.idleStop = "1h"
    edited.autosize.cpus.max = "8"
    _ = try await api.saveDefaultDockerSettings(edited, from: original)
    let put = try #require(fixture.requests.last { $0.method == "PUT" })
    let body = try #require(try JSONSerialization.jsonObject(with: put.body) as? NSDictionary)
    let wanted: NSDictionary = ["cpus": 4, "idleStop": "1h", "autosize": ["cpus": [2, 8]], "prune": ["every": "12h"]]
    #expect(body == wanted)
}

@Test func actionsRunAsJobsAndAFailedJobThrowsItsError() async throws {
    let fixture = try WireFixture { request, _ in
        switch (request.method, request.path) {
        case ("POST", "/v1/docker/default/ensure"): .http(202, #"{"jobId":"j1"}"#)
        case ("POST", "/v1/docker/default/maintain"): .http(202, #"{"jobId":"j2"}"#)
        case ("GET", "/v1/jobs/j1"): .http(200, #"{"jobId":"j1","status":"succeeded","log":[]}"#)
        case ("GET", "/v1/jobs/j2"):
            .http(200, #"{"jobId":"j2","status":"failed","log":["x"],"error":"guest agent not ready"}"#)
        default: .http(404, #"{"error":{"code":"not_found"}}"#)
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    try await api.runDefaultDocker(.ensure)
    await #expect(throws: NativeMessage(verbatim: "guest agent not ready")) { try await api.runDefaultDocker(.cleanUp) }
    let maintain = try #require(fixture.requests.first { $0.path == "/v1/docker/default/maintain" })
    #expect(String(decoding: maintain.body, as: UTF8.self) == #"{"now":true}"#)
    #expect(fixture.requests.first { $0.path == "/v1/docker/default/ensure" }?.body.isEmpty == true)
}

@Test func containersOfAStoppedDefaultVMAreNotRead() async throws {
    let running = Mutex(false)
    let fixture = try WireFixture { request, _ in
        let state = running.withLock { $0 } ? "running" : "stopped"
        return switch request.path {
        case "/v1/vms": .http(200, #"{"vms":[{"id":"default/docker","roles":["docker"],"state":"\#(state)"}]}"#)
        case "/v1/projects/default/containers": .http(200, #"{"summary":{"containers":[{"id":"abc","names":"web","state":"running"}]}}"#)
        default: .http(404, #"{"error":{"code":"not_found"}}"#)
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let stopped = try await api.defaultDockerContainers()
    #expect(stopped.host == .inactive("stopped") && stopped.containers.isEmpty)
    #expect(!fixture.requests.contains { $0.path.contains("/containers") })
    running.withLock { $0 = true }
    let up = try await api.defaultDockerContainers()
    #expect(up.host == .running(vmID: "default/docker") && up.projectName == "default")
    #expect(up.containers.map(\.id) == ["abc"])
}
