import Foundation
import Synchronization
import Testing
@testable import SupervisorKit

@MainActor
struct ImageResourcesTests {
    private nonisolated static let inventory = #"""
        {
          "summary":{"host_agent_version":"2","images_dir":"/fixture/images"},
          "catalog":[{"alias":"ubuntu-latest","aliases":["ubuntu"],"distribution":"Ubuntu","release":"24.04"},
                     {"alias":"fedora","distribution":"Fedora","release":"42"}],
          "images":[{"alias":"ubuntu-latest","canonical_alias":"ubuntu-latest","aliases":["ubuntu"],
                     "baked":true,"sealed":true,"tags":[
                        {"tag":"v1","baked":true,"sealed":true,"agent_version":"1"},
                        {"tag":"draft","baked":true,"sealed":false}]}]
        }
        """#

    private func model(_ fixture: WireFixture) throws -> ImageResourceModel {
        let endpoint = try SupervisorEndpoint.resolve(environment: fixture.environment)
        return ImageResourceModel(client: SupervisorClient(endpoint: endpoint), pollInterval: .milliseconds(5))
    }

    private func awaitState(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(), "Zeitüberschreitung beim Beobachten des Image-Jobs")
    }

    @Test func inventoryAndPinConfirmation() async throws {
        let fixture = try WireFixture { _, _ in .http(200, Self.inventory) }
        defer { fixture.close() }
        let host = try model(fixture)
        await host.reload()
        #expect(host.inventory?.aliases == ["fedora", "ubuntu", "ubuntu-latest"])
        #expect(host.inventory?.local("ubuntu")?.tags?.first?.agent_version == "1")
        #expect(host.proposal(.pull, alias: "fedora", tag: "") != nil)
        #expect(host.proposal(.bake, alias: "fedora", tag: "v1") == nil)
        #expect(host.proposal(.pull, alias: "unknown", tag: "") == nil)
        #expect(host.proposal(.bake, alias: "ubuntu", tag: "invalid/tag") == nil)
        #expect(host.proposal(.seal, alias: "ubuntu", tag: "draft")?.replacesTag == false)
        #expect(host.proposal(.bake, alias: "ubuntu", tag: "new")?.replacesTag == false)
        for action in [ImageAction.bake, .seal, .rebake] {
            let request = try #require(host.proposal(action, alias: "ubuntu", tag: " v1 "))
            #expect(request.replacesTag && request.tag == "v1")
            #expect(!host.start(request))
        }
        #expect(host.operation == nil)
        #expect(fixture.requests.map(\.method) == ["GET"])
        #expect(ImageResourceModel.validTag(String(repeating: "A", count: 64)))
        #expect(!ImageResourceModel.validTag(String(repeating: "A", count: 65)))
        #expect(!ImageResourceModel.validTag(".base"))
        #expect(!ImageResourceModel.validTag("fünf"))
    }

    @Test(arguments: ImageAction.allCases)
    func onePostFollowsAcceptedJobThroughNavigation(action: ImageAction) async throws {
        let finish = Mutex(false)
        let fixture = try WireFixture { request, attempt in
            if request.path == "/v1/images" { return .http(200, Self.inventory) }
            if request.method == "POST" { return .http(202, #"{"jobId":"img/1"}"#) }
            guard request.path == "/v1/jobs/img%2F1" else { return .http(404, "{}") }
            if attempt == 1 { return .close }
            if finish.withLock({ $0 }) {
                return .http(200, #"{"jobId":"img/1","status":"succeeded","log":["begin","[builder-serial] ready","end"],"result":{"summary":{"message":"Image fertig"}}}"#)
            }
            return .http(200, #"{"jobId":"img/1","status":"running","log":["begin","[builder-serial] ready"]}"#)
        }
        defer { fixture.close() }
        let host = try model(fixture)
        await host.reload()
        let request = try #require(host.proposal(action, alias: "ubuntu", tag: "v1"))
        #expect(host.start(request, confirmed: true))
        #expect(!host.start(request, confirmed: true))
        try await awaitState { host.runState == .running }
        #expect(host.jobID == "img/1")
        #expect(host.log == ["begin", "[builder-serial] ready"])
        await host.reload() // Re-entering the host resource page only refreshes inventory.
        #expect(host.operation?.id == request.id)
        #expect(host.busy && host.proposal(.pull, alias: "ubuntu", tag: "") == nil)
        finish.withLock { $0 = true }
        try await awaitState { host.runState == .succeeded && !host.loading }
        #expect(host.jobMessage?.text(.enUS) == "Image fertig")
        #expect(host.log == ["begin", "[builder-serial] ready", "end"])
        #expect(!host.start(request, confirmed: true))
        let posts = fixture.requests.filter { $0.method == "POST" }
        #expect(posts.count == 1)
        let post = try #require(posts.first)
        #expect(post.path == "/v1/images/ubuntu/" + action.rawValue)
        if action == .pull { #expect(post.body.isEmpty) }
        else {
            let body = try #require(JSONSerialization.jsonObject(with: post.body) as? [String: Any])
            #expect(body["tag"] as? String == "v1")
            #expect(body["force"] as? Bool == (action == .rebake ? nil : true))
        }
    }

    @Test func emptyStoreOffersCatalogPullAndStaleInventoryBlocksWrites() async throws {
        let empty = #"{"images":[],"catalog":[{"alias":"fedora","distribution":"Fedora","release":"42"}]}"#
        let fixture = try WireFixture { _, attempt in
            attempt == 1 ? .http(200, empty) : .http(403, "{}")
        }
        defer { fixture.close() }
        let host = try model(fixture)
        await host.reload()
        #expect(host.inventory?.images.isEmpty == true)
        let offer = try #require(host.proposal(.pull, alias: "fedora", tag: ""))
        #expect(host.proposal(.bake, alias: "fedora", tag: "v1") == nil)
        await host.reload()
        #expect(host.inventoryError != nil)
        #expect(!host.start(offer))
        #expect(fixture.requests.map(\.method) == ["GET", "GET"])
    }

    @Test func lostAcknowledgementNeverReplaysMutation() async throws {
        let fixture = try WireFixture { request, _ in
            request.method == "POST" ? .close : .http(200, Self.inventory)
        }
        defer { fixture.close() }
        let host = try model(fixture)
        await host.reload()
        let request = try #require(host.proposal(.bake, alias: "ubuntu", tag: "release-3"))
        #expect(host.start(request))
        try await awaitState { host.runState == .unavailable }
        #expect(host.jobID == nil)
        #expect(host.jobMessage?.text(.deDE).contains("Annahme") == true)
        #expect(host.jobMessage?.text(.enUS).contains("may have accepted") == true)
        await host.reload()
        #expect(!host.start(request))
        #expect(fixture.requests.filter { $0.method == "POST" }.count == 1)
    }

    @Test func retainsObservedLogAcrossRotationAndFailedJob() async throws {
        let lines = (1...496).map { "line \($0)" }
        let first = lines + ["9%"]
        let second = lines + ["72%", "[builder-serial] boot", "same", "same"]
        let tail = ["[builder-serial] mount failed", "exited"]
        let last = Array((second + tail).suffix(500))
        func job(_ log: [String], failed: Bool = false) throws -> String {
            var body: [String: Any] = ["jobId": "id", "status": failed ? "failed" : "running", "log": log]
            if failed { body["error"] = "Build fehlgeschlagen" }
            return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        }
        let snapshots = try [job(first), job(second), job(last, failed: true)]
        let fixture = try WireFixture { request, attempt in
            if request.path == "/v1/images" { return .http(200, Self.inventory) }
            if request.method == "POST" { return .http(202, #"{"jobId":"id"}"#) }
            return .http(200, snapshots[min(2, attempt - 1)])
        }
        defer { fixture.close() }
        let host = try model(fixture)
        await host.reload()
        let request = try #require(host.proposal(.seal, alias: "ubuntu", tag: "draft"))
        #expect(host.start(request))
        try await awaitState { host.runState == .failed && !host.loading }
        #expect(host.jobMessage?.text(.enUS) == "Build fehlgeschlagen")
        #expect(host.log == second + tail)
        #expect(!host.logMayHaveGap)
        #expect(fixture.requests.filter { $0.method == "POST" }.count == 1)
    }
}
