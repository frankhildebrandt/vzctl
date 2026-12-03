import Foundation
import SupervisorKit
import Testing

// check-workspace.sh --probe provides the running process-only guest and verifies its SIGTERM marker.
@Test(.enabled(if: ProcessInfo.processInfo.environment["VZCTL_NATIVE_REPLACEMENT_LAB"] != nil))
func replaceRunningStandaloneInLab() async throws {
    let raw = try #require(ProcessInfo.processInfo.environment["VZCTL_NATIVE_REPLACEMENT_LAB"])
    let lab = URL(fileURLWithPath: raw).resolvingSymlinksInPath()
    let tempRoot = URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath()
    try #require(lab.deletingLastPathComponent().path == tempRoot.path && lab.lastPathComponent.hasPrefix("vzn-"))
    let marker = try String(contentsOf: lab.appending(path: ".vzctl-native-app-lab"), encoding: .utf8)
    try #require(URL(fileURLWithPath: marker.trimmingCharacters(in: .newlines)).resolvingSymlinksInPath().path == lab.path)
    let state = lab.appending(path: "state")
    let endpoint = try SupervisorEndpoint.resolve(environment: [
        "VZCTL_STATE_DIR": state.path, "VZCTL_API_LISTEN": "unix:" + state.appending(path: "api.sock").path,
    ])
    let api = SupervisorClient(endpoint: endpoint)
    let original = try await api.inspectVM("solo")
    try #require(original.vm.state == "running")
    let instanceID = try #require(original.instanceID)
    var fields = VMEditFields()
    fields.from = try String(contentsOf: lab.appending(path: "two.path"), encoding: .utf8)
    fields.cpus = 3
    fields.diskGib = 1
    fields.memory = "1536"
    _ = try await api.editVM(.replace, id: "solo", stack: nil, fields: fields, present: true, expectedInstanceID: instanceID)
    let replaced = try await api.inspectVM("solo")
    #expect(replaced.vm.state == "stopped" && replaced.cpus == 3 && replaced.memoryMiB == 1536)
    #expect(try #require(replaced.instanceID) != instanceID)
}
