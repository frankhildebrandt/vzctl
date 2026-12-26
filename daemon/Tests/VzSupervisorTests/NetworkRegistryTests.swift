import Foundation
import Testing
@testable import VzDaemonKit
@testable import VzSupervisor

@Test func projectNetworkIdentityAcceptsConfigProjectNamesAndRejectsPathSegments() throws {
    for project in ["demo.prod", "demo..prod", "Demo_1-prod"] {
        let fixture = try RegistryFixture()
        defer { fixture.cleanup() }
        let network = try fixture.registry.create(
            name: "lan", cidr: "10.124.0.0/24", mode: "shared",
            labels: [:], project: project, stack: nil
        )
        #expect(network.id == "\(project)/lan")
        #expect(network.name == "lan")
    }
    for project in ["../demo", "demo/other", ".demo", "demo prod", "demo\n"] {
        let fixture = try RegistryFixture()
        defer { fixture.cleanup() }
        #expect(throws: NetworkRegistryError.self) {
            try fixture.registry.create(
                name: "lan", cidr: "10.124.0.0/24", mode: "shared",
                labels: [:], project: project, stack: nil
            )
        }
        #expect(fixture.backendState.reservations == 0)
    }
}

@Test func projectScopedNetworksKeepIdenticalShortNamesIsolated() throws {
    let fixture = try RegistryFixture()
    defer { fixture.cleanup() }
    for (project, cidr, ip) in [
        ("iq-store", "10.92.0.0/24", "10.92.0.10"),
        ("controller-lab", "10.123.0.0/24", "10.123.0.10"),
    ] {
        _ = try fixture.registry.create(
            name: "lan", cidr: cidr, mode: "shared",
            labels: [:], project: project, stack: "\(project):\(project)"
        )
        _ = try fixture.registry.attach(
            vmID: "\(project)/client", networkName: "lan", ip: ip,
            labels: [:], project: project, stack: "\(project):\(project)",
            vmIsStopped: true
        )
    }
    let snapshot = try fixture.registry.snapshot()
    #expect(snapshot.networks.count == 2)
    #expect(snapshot.networks.allSatisfy { $0.name == "lan" })
    #expect(Set(snapshot.attachments.map(\.project)) == ["iq-store", "controller-lab"])
    #expect(fixture.backendState.reservations == 2)
    #expect(fixture.backendState.releases == 0)
    _ = try fixture.registry.attach(
        vmID: "iq-store/client", networkName: "controller-lab/lan", ip: "10.123.0.11",
        labels: [:], project: "controller-lab", stack: "controller-lab:controller-lab",
        vmIsStopped: true
    )
    #expect(throws: NetworkRegistryError.self) {
        try fixture.registry.ensureVMNetwork(vmID: "iq-store/client", requestedNetwork: "lan", vmIsStopped: true)
    }
    let explicit = try fixture.registry.ensureVMNetwork(
        vmID: "iq-store/client", requestedNetwork: "controller-lab/lan", vmIsStopped: true
    )
    #expect(explicit.network.id == "controller-lab/lan")
}

@Test func networkCRUDPersistsMetadataAndBlocksAttachedDelete() throws {
    let fixture = try RegistryFixture()
    defer { fixture.cleanup() }

    let network = try fixture.registry.create(
        name: "dmz",
        cidr: "10.80.0.0/24",
        mode: "shared",
        labels: ["tier": "edge"],
        project: "demo",
        stack: "dev"
    )
    #expect(network.labels == ["tier": "edge"])
    let attachment = try fixture.registry.attach(
        vmID: "web",
        networkName: "dmz",
        ip: "10.80.0.10",
        labels: ["role": "frontend"],
        project: nil,
        stack: nil,
        vmIsStopped: true
    )
    #expect(attachment.project == "demo")
    #expect(attachment.stack == "dev")
    #expect(throws: NetworkRegistryError.self) {
        try fixture.registry.delete(name: "dmz")
    }

    try fixture.registry.detach(vmID: "web", networkName: "dmz", vmIsStopped: true)
    try fixture.registry.delete(name: "dmz")
    #expect(try fixture.registry.snapshot().networks.isEmpty)
    #expect(fixture.backendState.releases == 1)
}

@Test(arguments: [false, true])
func failedRuntimeReleaseCanBeRetriedWithoutLosingTheReservation(recreate: Bool) throws {
    let fixture = try RegistryFixture()
    defer { fixture.cleanup() }
    let network = try fixture.registry.create(
        name: "lan", cidr: "10.80.0.0/24", mode: "shared", labels: [:], project: "demo", stack: "demo:lab"
    )
    fixture.backendState.failNextRelease()
    #expect(throws: NetworkRegistryError.self) {
        if recreate {
            try fixture.registry.recreateRuntime(name: "lan", project: "demo")
        } else {
            try fixture.registry.delete(name: "lan", project: "demo")
        }
    }
    let saved = try #require(fixture.registry.snapshot().networks.first)
    #expect(saved.id == network.id)
    #expect(saved.cidr == network.cidr)
    #expect(fixture.backendState.releases == 0)
    try fixture.registry.delete(name: "lan", project: "demo")
    #expect(fixture.backendState.releases == 1)
    #expect(try fixture.registry.snapshot().networks.isEmpty)
}

@Test(arguments: ["absent", "present", "unavailable"])
func remoteReleaseRequiresConfirmedAbsenceAfterAMissingReply(outcome: String) throws {
    let path = "/tmp/vz-rel-\(UUID().uuidString).sock"
    let server = UDSJSONRPCServer(socketPath: path) { line, _ in
        guard let request = try? JSONRPCFraming.decode(JSONRPCRequest.self, from: line) else { return .none }
        let id = request.id ?? .null
        if request.method == "net.list", outcome != "unavailable" {
            let record = VzNetNetworkInfo(
                name: "demo/lan", cidr: "10.80.0.0/24", mode: "shared", natEgress: true, gateway: "10.80.0.254"
            )
            let networks: [JSONValue] = outcome == "present" ? [record.json] : []
            return .respond(JSONRPCResponse(result: .object(["networks": .array(networks)]), id: id))
        }
        return .respond(JSONRPCResponse(error: JSONRPCError(code: -32031, message: "conflict"), id: id))
    }
    try server.start()
    defer { server.stop() }
    let backend = RemoteVzNetBackend(client: VzNetClient(socketPath: path, timeoutSeconds: 2))
    let handle = RemoteVmnetHandle(name: "demo/lan")
    if outcome == "absent" {
        try backend.release(name: handle.name, handle: handle)
    } else {
        #expect(throws: NetworkRegistryError.self) { try backend.release(name: handle.name, handle: handle) }
    }
}

@Test func stoppedVMRuleAndUniqueIPAreEnforced() throws {
    let fixture = try RegistryFixture()
    defer { fixture.cleanup() }
    _ = try fixture.registry.create(
        name: "dmz",
        cidr: "10.80.0.0/24",
        mode: "shared",
        labels: [:],
        project: nil,
        stack: nil
    )

    #expect(throws: NetworkRegistryError.self) {
        try fixture.registry.attach(
            vmID: "web",
            networkName: "dmz",
            ip: "10.80.0.10",
            labels: [:],
            project: nil,
            stack: nil,
            vmIsStopped: false
        )
    }
    _ = try fixture.registry.attach(
        vmID: "web",
        networkName: "dmz",
        ip: "10.80.0.10",
        labels: [:],
        project: nil,
        stack: nil,
        vmIsStopped: true
    )
    let router = try fixture.registry.attach(
        vmID: "router",
        networkName: "dmz",
        ip: "10.80.0.2",
        labels: [:],
        project: nil,
        stack: nil,
        vmIsStopped: true
    )
    #expect(router.ip == "10.80.0.2")
    #expect(throws: NetworkRegistryError.self) {
        try fixture.registry.attach(
            vmID: "api",
            networkName: "dmz",
            ip: "10.80.0.10",
            labels: [:],
            project: nil,
            stack: nil,
            vmIsStopped: true
        )
    }
}

@Test func restartRebuildsDesiredNetworksAndCleanShutdownReleasesRefs() throws {
    let directory = temporaryDirectory("restart")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = try StateDatabase(path: directory.appendingPathComponent("state.sqlite").path)
    let backendState = BackendState()
    var first: NetworkRegistry? = try NetworkRegistry(
        database: database,
        backend: RecordingBackend(state: backendState)
    )
    _ = try first?.create(
        name: "dmz",
        cidr: "10.80.0.0/24",
        mode: "shared",
        labels: [:],
        project: "demo",
        stack: "dev"
    )
    #expect(backendState.reservations == 1)
    first?.shutdown()
    first = nil
    #expect(backendState.releases == 1)

    let rebuilt = try NetworkRegistry(
        database: database,
        backend: RecordingBackend(state: backendState)
    )
    #expect(backendState.reservations == 2)
    #expect(try rebuilt.snapshot().networks.first?.runtimeState == "active")
    rebuilt.shutdown()
    #expect(backendState.releases == 2)
}

@Test func explicitRuntimeRecreateKeepsDesiredIdentityAndAttachments() throws {
    let fixture = try RegistryFixture()
    defer { fixture.cleanup() }
    _ = try fixture.registry.create(
        name: "dmz", cidr: "10.80.0.0/24", mode: "shared",
        labels: [:], project: "demo", stack: "dev"
    )
    _ = try fixture.registry.attach(
        vmID: "demo/web", networkName: "dmz", ip: "10.80.0.10",
        labels: [:], project: "demo", stack: "dev", vmIsStopped: true
    )
    let before = try fixture.registry.snapshot()

    try fixture.registry.recreateRuntime(name: "dmz")

    let after = try fixture.registry.snapshot()
    #expect(after.networks.map(\.name) == before.networks.map(\.name))
    #expect(after.networks.map(\.cidr) == before.networks.map(\.cidr))
    #expect(after.attachments == before.attachments)
    #expect(fixture.backendState.reservations == 2)
    #expect(fixture.backendState.releases == 1)
}

@Test func defaultNetworkIsIdempotentPersistentAndAllocatesGuestIPs() throws {
    let fixture = try RegistryFixture()
    defer { fixture.cleanup() }

    let first = try fixture.registry.setDefault(name: "lan", cidr: "10.70.0.0/24")
    let second = try fixture.registry.setDefault(name: "lan", cidr: "10.70.0.0/24")
    #expect(first.name == "lan")
    #expect(second == first)
    #expect(fixture.backendState.reservations == 1)
    #expect(try fixture.registry.defaultNetwork()?.0 == first)

    let web = try fixture.registry.ensureVMNetwork(
        vmID: "web",
        requestedNetwork: nil,
        vmIsStopped: true
    )
    let api = try fixture.registry.ensureVMNetwork(
        vmID: "api",
        requestedNetwork: nil,
        vmIsStopped: true
    )
    #expect(web.attachment.ip == "10.70.0.10")
    #expect(api.attachment.ip == "10.70.0.11")
    #expect(web.automatic)
    #expect(web.created)

    let repeated = try fixture.registry.ensureVMNetwork(
        vmID: "web",
        requestedNetwork: nil,
        vmIsStopped: true
    )
    #expect(repeated.attachment == web.attachment)
    #expect(!repeated.created)
}

@Test func explicitAttachmentWinsAndReplacesAutomaticDefault() throws {
    let fixture = try RegistryFixture()
    defer { fixture.cleanup() }
    _ = try fixture.registry.setDefault(name: "lan", cidr: "10.70.0.0/24")
    _ = try fixture.registry.create(
        name: "dmz",
        cidr: "10.80.0.0/24",
        mode: "shared",
        labels: [:],
        project: nil,
        stack: nil
    )
    _ = try fixture.registry.ensureVMNetwork(
        vmID: "web",
        requestedNetwork: nil,
        vmIsStopped: true
    )

    let explicit = try fixture.registry.attach(
        vmID: "web",
        networkName: "dmz",
        ip: "10.80.0.10",
        labels: [:],
        project: nil,
        stack: nil,
        vmIsStopped: true
    )
    let attachments = try fixture.registry.snapshot().attachments.filter { $0.vmID == "web" }
    #expect(attachments == [explicit])

    let selected = try fixture.registry.ensureVMNetwork(
        vmID: "web",
        requestedNetwork: nil,
        vmIsStopped: true
    )
    #expect(selected.attachment == explicit)
    #expect(!selected.automatic)
    #expect(!selected.created)
}

@Test func requestedCreateNetworkOverridesAutomaticWithoutDoubleAttach() throws {
    let fixture = try RegistryFixture()
    defer { fixture.cleanup() }
    _ = try fixture.registry.setDefault(name: "lan", cidr: "10.70.0.0/24")
    _ = try fixture.registry.create(
        name: "dmz",
        cidr: "10.80.0.0/24",
        mode: "shared",
        labels: [:],
        project: nil,
        stack: nil
    )
    _ = try fixture.registry.ensureVMNetwork(
        vmID: "web",
        requestedNetwork: nil,
        vmIsStopped: true
    )

    let selected = try fixture.registry.ensureVMNetwork(
        vmID: "web",
        requestedNetwork: "dmz",
        vmIsStopped: true
    )
    #expect(selected.network.name == "dmz")
    #expect(selected.attachment.ip == "10.80.0.10")
    #expect(!selected.automatic)
    #expect(try fixture.registry.snapshot().attachments.filter { $0.vmID == "web" }.count == 1)
}

@Test func ensureVMNetworkMatchesAmongMultiHomedExplicitAttachments() throws {
    let fixture = try RegistryFixture()
    defer { fixture.cleanup() }
    _ = try fixture.registry.create(
        name: "lan",
        cidr: "10.90.0.0/24",
        mode: "shared",
        natEgress: false,
        labels: [:],
        project: "edge-dmz",
        stack: "edge-dmz:edge-dmz"
    )
    _ = try fixture.registry.create(
        name: "containers",
        cidr: "10.95.0.0/24",
        mode: "shared",
        natEgress: false,
        backend: NetworkRecord.backendDocker,
        labels: [:],
        project: "edge-dmz",
        stack: "edge-dmz:edge-dmz"
    )
    // Insert containers first so .first would previously pick the wrong NIC.
    _ = try fixture.registry.attach(
        vmID: "edge-dmz/docker",
        networkName: "containers",
        ip: "10.95.0.2",
        labels: ["managed-by": "vzctl"],
        project: "edge-dmz",
        stack: "edge-dmz:edge-dmz",
        vmIsStopped: true
    )
    let lan = try fixture.registry.attach(
        vmID: "edge-dmz/docker",
        networkName: "lan",
        ip: "10.90.0.10",
        labels: ["managed-by": "vzctl", "vzctl.dev/dns-services": "docker"],
        project: "edge-dmz",
        stack: "edge-dmz:edge-dmz",
        vmIsStopped: true
    )

    let selected = try fixture.registry.ensureVMNetwork(
        vmID: "edge-dmz/docker",
        requestedNetwork: "lan",
        vmIsStopped: true
    )
    #expect(selected.attachment == lan)
    #expect(selected.network.name == "lan")
    #expect(!selected.created)

    #expect(throws: NetworkRegistryError.self) {
        try fixture.registry.ensureVMNetwork(
            vmID: "edge-dmz/docker",
            requestedNetwork: "dmz",
            vmIsStopped: true
        )
    }
}

private struct RegistryFixture {
    let directory: URL
    let backendState: BackendState
    let registry: NetworkRegistry

    init() throws {
        directory = temporaryDirectory("fixture")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try StateDatabase(path: directory.appendingPathComponent("state.sqlite").path)
        backendState = BackendState()
        registry = try NetworkRegistry(
            database: database,
            backend: RecordingBackend(state: backendState)
        )
    }

    func cleanup() {
        registry.shutdown()
        try? FileManager.default.removeItem(at: directory)
    }
}

private final class BackendState: @unchecked Sendable {
    private let lock = NSLock()
    private var reservationCount = 0
    private var releaseCount = 0
    private var failRelease = false

    var reservations: Int { lock.withLock { reservationCount } }
    var releases: Int { lock.withLock { releaseCount } }

    func reserve() {
        lock.withLock { reservationCount += 1 }
    }

    func failNextRelease() {
        lock.withLock { failRelease = true }
    }

    func release() throws {
        try lock.withLock {
            if failRelease {
                failRelease = false
                throw NetworkRegistryError.runtime("vz-net unavailable")
            }
            releaseCount += 1
        }
    }
}

private struct RecordingBackend: NetworkRuntimeBackend {
    let state: BackendState
    var releasesOnShutdown: Bool { true }

    func reserve(_ network: NetworkRecord) throws -> any NetworkRuntimeHandle {
        state.reserve()
        return RecordingHandle(name: network.name, state: state)
    }

    func serialize(name: String, handle: any NetworkRuntimeHandle) throws -> Data {
        _ = name
        _ = handle
        return Data("test-serialization".utf8)
    }

    func release(name: String, handle: any NetworkRuntimeHandle) throws {
        _ = name
        _ = handle
        try state.release()
    }
}

private final class RecordingHandle: NetworkRuntimeHandle, @unchecked Sendable {
    let name: String
    let state: BackendState

    init(name: String, state: BackendState) {
        self.name = name
        self.state = state
    }
}

private func temporaryDirectory(_ label: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
        "vzctl-network-\(label)-\(UUID().uuidString)",
        isDirectory: true
    )
}
