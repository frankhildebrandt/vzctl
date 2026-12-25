import Foundation
import Synchronization
import Testing
@testable import SupervisorKit

private func client(_ fixture: WireFixture) throws -> SupervisorClient {
    SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
}

private let missing = #"{"location":"AAAA","volume":"SSD","state":"missing"}"#
private let status = #"""
{"apiVersion":"vzctl.dev/v1","command":"storage.status","exit_code":0,"status":"ok","summary":{
 "default":\#(missing),"library":{"location":"internal","state":"available"},
 "volumes":[{"uuid":null,"name":"Stick","mount":"/Volumes/Stick","filesystem":"exfat","state":"available",
   "usable":false,"problem":"is exfat, not APFS","free_bytes":5,"total_bytes":9},
  {"uuid":"AAAA","name":"SSD","state":"missing","usable":false}],
 "stacks":[{"name":"lab","choice":"internal","vms":[{"id":"lab/a","storage":{"location":"internal","state":"available"}}]},
  {"name":"shop","choice":"default","vms":[{"id":"shop/web","storage":\#(missing)},{"id":"shop/db","storage":\#(missing)}]}]}}
"""#

@Test func storageStatusNamesMissingVolumesAndTheirVMs() async throws {
    let fixture = try WireFixture { request, _ in
        request.path == "/v1/storage" ? .http(200, status) : .http(404, "{}")
    }
    defer { fixture.close() }
    let value = try await client(fixture).storageStatus()
    #expect(value.volumes.map(\.usable) == [false, false] && value.volumes[0].problem == "is exfat, not APFS")
    #expect(value.shortages.map(\.vms) == [["shop/db", "shop/web"]])
    #expect(value.shortages.first?.place.problem?.text(.deDE) == "Datenträger „SSD“ fehlt")
}

@Test func aVolumeWaitingForPermissionPointsAtTheDialog() throws {
    let json = Data(#"{"location":"AAAA","volume":"SSD","state":"waiting"}"#.utf8)
    let place = try JSONDecoder().decode(StoragePlace.self, from: json)
    #expect(place.problem?.text(.deDE) == "Zugriff auf „SSD“ bestätigen")
    #expect(place.remedy?.text(.deDE).contains("vz-supervisor") == true)
}

@Test func storageChangesRunAsJobsAndASecondOneIsRefused() async throws {
    let fixture = try WireFixture { request, _ in
        switch (request.method, request.path) {
        case ("POST", "/v1/storage/default"): .http(202, #"{"jobId":"j1"}"#)
        case ("POST", "/v1/storage/stacks/shop"): .http(409, #"{"error":{"code":"conflict","message":"busy"}}"#)
        case ("GET", "/v1/jobs"):
            .http(200, #"{"jobs":[{"jobId":"j0","kind":"stack.up","status":"running"},{"jobId":"j1","kind":"storage.default","status":"running"}]}"#)
        case ("GET", "/v1/jobs/j1"): .http(200, #"{"jobId":"j1","status":"failed","log":["x"],"error":"volume full"}"#)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = try client(fixture)
    #expect(try await api.startStorageChange(.setDefault(volume: "AAAA", migrate: true)) == "j1")
    let body = try #require(fixture.requests.first { $0.method == "POST" }?.body)
    #expect(String(decoding: body, as: UTF8.self) == #"{"migrate":true,"volume":"AAAA"}"#)
    #expect(try await api.runningStorageJob() == "j1")
    await #expect(throws: NativeMessage(verbatim: "volume full")) { try await api.followStorageJob("j1") { _ in } }
    await #expect(throws: NativeMessage.self) { try await api.startStorageChange(.moveStack("shop", volume: "internal")) }
}

@Test func startingAVMWithoutItsVolumeAsksToConnectIt() async throws {
    let connected = Mutex(false)
    let fixture = try WireFixture { request, _ in
        let place = connected.withLock { $0 } ? #"{"location":"AAAA","volume":"SSD","state":"available"}"# : missing
        return request.method == "POST"
            ? .http(409, #"{"error":{"code":"failed_precondition","message":"no"}}"#)
            : .http(200, #"{"vm":{"id":"shop/web","state":"stopped","storage":\#(place)}}"#)
    }
    defer { fixture.close() }
    let api = try client(fixture)
    let remedy = try #require(StoragePlace(location: "AAAA", volume: "SSD", state: .missing).remedy)
    await #expect(throws: remedy) { try await api.lifecycle(.start, id: "shop/web") }
    connected.withLock { $0 = true }
    await #expect(throws: SupervisorAPIError.self) { try await api.lifecycle(.start, id: "shop/web") }
}

@Test func aStackOnAMissingVolumeAsksForItFirst() throws {
    let json = #"{"sections":{"stack":{"ok":true,"data":{"project":"shop","phase":"down","items":[{"id":"web","state":"stopped","storage":\#(missing)}]}},"#
        + #""apply":{"ok":true,"data":{"journal":null,"lease":null}}}}"#
    let status = try JSONDecoder().decode(StackStatus.self, from: Data(json.utf8))
    let place = StoragePlace(location: "AAAA", volume: "SSD", state: .missing)
    #expect(StackNextStep.next(status: status, current: true, busy: false, plan: nil) == .connect(place))
    #expect(status.runtimeVMs.first?.storage == place)
}
