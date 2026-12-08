import Testing
@testable import VzDaemonKit

private let networks = [
    NetworkRecord(name: "core", id: "n/core", cidr: "10.90.0.0/24", project: "n"),
    NetworkRecord(name: "external", id: "n/external", cidr: "10.91.0.0/24", project: "n"),
    NetworkRecord(name: "core", id: "o/core", cidr: "10.70.0.0/24", project: "o"),
]

private func attach(_ vmID: String, _ network: String, _ ip: String) -> NetworkAttachmentRecord {
    let project = String(vmID.prefix { $0 != "/" })
    return NetworkAttachmentRecord(
        vmID: vmID, networkName: network, networkID: "\(project)/\(network)",
        ip: ip, project: project
    )
}

private let attachments = [
    attach("n/main", "core", "10.90.0.2"),
    attach("n/main", "external", "10.91.0.2"),
    attach("n/home", "core", "10.90.0.10"),
    attach("n/ext", "external", "10.91.0.10"),
    attach("n/both", "core", "10.90.0.11"),
    attach("n/both", "external", "10.91.0.11"),
    attach("o/home", "core", "10.70.0.10"),
]

private let routes = [
    MemberRouteSpec(name: "core-to-external", from: "core", to: "external", via: "main"),
    MemberRouteSpec(name: "external-to-core", from: "external", to: "core", via: "main"),
]

private let running: Set<String> = ["n/main", "n/home", "n/ext", "n/both", "o/home"]

@Test func memberRoutesPointMembersAtTheRouterIPOnTheirNetwork() throws {
    let plan = try MemberRoutes.plan(
        project: "n", specs: routes, networks: networks,
        attachments: attachments, memberVMs: running
    )
    #expect(plan["n/home"] == [StaticRoute(destination: "10.91.0.0/24", via: "10.90.0.2")])
    #expect(plan["n/ext"] == [StaticRoute(destination: "10.90.0.0/24", via: "10.91.0.2")])
    // Router and VMs attached to both networks need no route but stay in the
    // plan with an empty set, so stale routes get removed.
    #expect(plan["n/main"] == [])
    #expect(plan["n/both"] == [])
    #expect(plan["o/home"] == nil)
}

@Test func memberRoutesSkipStoppedVMsAndEmptySpecsStillCleanUp() throws {
    let plan = try MemberRoutes.plan(
        project: "n", specs: [], networks: networks,
        attachments: attachments, memberVMs: ["n/home"]
    )
    #expect(plan == ["n/home": []])
}

@Test func memberRoutesRejectUnknownNetworksAndDetachedRouters() {
    let unknown = MemberRouteSpec(name: "r", from: "core", to: "dmz", via: "main")
    #expect(throws: RouteApplyError.invalid("route r: network dmz not found")) {
        try MemberRoutes.plan(
            project: "n", specs: [unknown], networks: networks,
            attachments: attachments, memberVMs: running
        )
    }
    let detached = MemberRouteSpec(name: "r", from: "core", to: "external", via: "ext")
    #expect(throws: RouteApplyError.invalid("route r: via ext is not attached to network core")) {
        try MemberRoutes.plan(
            project: "n", specs: [detached], networks: networks,
            attachments: attachments, memberVMs: running
        )
    }
}

@Test func memberRouteSpecParsesRequestJSON() throws {
    let spec = try MemberRouteSpec(json: .object([
        "name": .string("r"), "from": .string("core"),
        "to": .string("external"), "via": .string("main"),
    ]))
    #expect(spec == MemberRouteSpec(name: "r", from: "core", to: "external", via: "main"))
    #expect(throws: RouteApplyError.self) {
        try MemberRouteSpec(json: .object(["name": .string("r")]))
    }
    #expect(MemberRoutes.guestInput([
        StaticRoute(destination: "10.91.0.0/24", via: "10.90.0.2"),
    ]) == "10.91.0.0/24 10.90.0.2\n")
}
