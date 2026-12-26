import Foundation
import Testing
@testable import SupervisorKit

@Test func dockerImagesAndVolumesReportTheirUse() async throws {
    let fixture = try WireFixture { request, _ in
        switch request.path {
        case "/v1/projects/blue/images": .http(200, #"""
        {"summary":{"images":[
          {"id":"sha256:aa","reference":"alpine:3","repository":"alpine","tag":"3","size":"13.6MB","created":"9 days ago","containers":2},
          {"id":"sha256:bb","reference":"sha256:bb","repository":null,"tag":null,"size":"1MB","created":"now","containers":null}]}}
        """#)
        case "/v1/projects/blue/volumes": .http(200, #"""
        {"summary":{"volumes":[
          {"name":"data","driver":"local","size":"1GB","containers":1,"usedBy":["db"]},
          {"name":"old","driver":"local","size":"0B","containers":0,"usedBy":[]}]}}
        """#)
        default: .http(404, "{}")
        }
    }
    defer { fixture.close() }
    let api = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let images = try await api.dockerImages(projectName: "blue")
    #expect(images.map(\.reference) == ["alpine:3", "sha256:bb"])
    #expect(images.map(\.inUse) == [true, false] && images[1].tag == nil)
    let volumes = try await api.dockerVolumes(projectName: "blue")
    #expect(volumes.map(\.inUse) == [true, false] && volumes[0].usedBy == ["db"])
}

@Test func dockerRemovalsAddressExactlyOneObject() async throws {
    let fixture = try WireFixture { request, _ in
        request.path.hasSuffix("/logs") ? .http(200, #"{"summary":{"logs":"a\nb"}}"#) : .http(200, #"{"summary":{}}"#)
    }
    defer { fixture.close() }
    let api = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    try await api.removeDockerImage("ghcr.io/a/b:1", projectName: "blue")
    try await api.removeDockerVolume("data", projectName: "blue")
    try await api.updateContainer(.remove, projectName: "blue", id: "web")
    try await api.createDockerVolume("new", projectName: "blue")
    #expect(try await api.containerLogs(projectName: "blue", id: "web") == "a\nb")
    let calls = fixture.requests.map { $0.method + " " + $0.path }
    #expect(calls[0].hasPrefix("DELETE /v1/projects/blue/images/ghcr.io%2Fa%2Fb"))
    #expect(calls[1] == "DELETE /v1/projects/blue/volumes/data")
    #expect(calls[2].hasPrefix("DELETE /v1/projects/blue/containers/web"))
    #expect(calls[3] == "POST /v1/projects/blue/volumes")
    #expect(String(decoding: fixture.requests[3].body, as: UTF8.self) == #"{"name":"new"}"#)
}

@Test func aRefusedRemovalShowsDockersReason() async throws {
    let fixture = try WireFixture { _, _ in
        .http(200, #"{"status":"fail","exit_code":1,"summary":{"message":"volume is in use"}}"#)
    }
    defer { fixture.close() }
    let api = SupervisorClient(endpoint: try .resolve(environment: fixture.environment))
    let error = await #expect(throws: SupervisorAPIError.self) { try await api.removeDockerVolume("data", projectName: "blue") }
    #expect(error?.message == "volume is in use")
}
