import Foundation
import Testing
@testable import SupervisorKit

private func example() throws -> (yaml: String, diagram: String) {
    let suite = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let example = suite.appendingPathComponent("../../../../examples/edge-dmz", isDirectory: true)
    return (try String(contentsOf: example.appendingPathComponent("hypernetwork.config.yaml"), encoding: .utf8),
            try String(contentsOf: example.appendingPathComponent(".vzctl/diagram.json"), encoding: .utf8))
}

@Test func demoWindowsKeepEditsJobsAndVMStateIndependent() async throws {
    let seed = try example()
    let one = try DemoProject(yaml: seed.yaml, diagram: seed.diagram)
    let two = try DemoProject(yaml: seed.yaml, diagram: seed.diagram)
    let id = one.project.id
    #expect(one.project.path == "/demo/edge-dmz")
    let initial = try await one.stackStatus(id)
    #expect(initial.inventory?.items.map(\.id) == ["edge-dmz/docker", "edge-dmz/host", "edge-dmz/router", "edge-dmz/web"])
    #expect(initial.inventory?.phase == "running")
    let changed = seed.yaml.replacingOccurrences(of: "\n    host:\n", with: "\n    explorer:\n")
    try await one.write(.config, text: changed, expected: seed.yaml)
    try await one.write(.diagram, text: #"{"nodes":{"vm:explorer":{"x":200,"y":88}}}"#, expected: seed.diagram)
    #expect(await one.config() == changed)
    #expect(await two.config() == seed.yaml)
    #expect(await two.diagram() == seed.diagram)
    #expect(try example().yaml == seed.yaml)
    let plan = try await one.stackPlan(id)
    #expect(plan.actions.map(\.name) == ["edge-dmz/explorer", "edge-dmz/host"])
    let job = try await one.startStackOperation(.apply, projectID: id, force: false)
    #expect(try await one.job(job).status == .succeeded)
    await #expect(throws: (any Error).self) { try await two.job(job) }
    #expect(try await one.stackPlan(id).actions.isEmpty)
    let preview = try await one.stackPurgePlan(id)
    #expect(preview.actions.contains { $0.vm_id == "edge-dmz/explorer" })
    await #expect(throws: (any Error).self) {
        try await two.startStackOperation(.purge, projectID: id, force: false, purgePlan: preview)
    }
    _ = try await one.startStackOperation(.purge, projectID: id, force: false, purgePlan: preview)
    #expect(try await one.stackStatus(id).inventory?.items.allSatisfy { !$0.present } == true)
    #expect(try await two.stackStatus(id).inventory?.phase == "running")
    await #expect(throws: (any Error).self) { try await one.startStackOperation(.down, projectID: "different", force: false) }
    await #expect(throws: (any Error).self) { try await one.write(.config, text: "invalid: [", expected: changed) }
    #expect(await one.config() == changed)
}

@Test @MainActor func realOperationsModelFollowsDemoJobs() async throws {
    let seed = try example()
    let demo = try DemoProject(yaml: seed.yaml, diagram: seed.diagram)
    let operations = ProjectOperations(project: demo.project, client: demo, pollInterval: .milliseconds(5))
    await operations.refreshStatus()
    #expect(operations.allows(.down))
    operations.submit(.down, journalID: nil)
    let deadline = ContinuousClock.now + .seconds(3)
    while operations.busy && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(operations.job?.status == .succeeded)
    #expect(operations.status?.inventory?.phase == "down")
    #expect(operations.job?.log.first?.contains("edge-dmz") == true)
    #expect(try await operations.readPlan().actions.allSatisfy { $0.action == "start" })
}
