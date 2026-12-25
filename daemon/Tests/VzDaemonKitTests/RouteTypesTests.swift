import Testing
@testable import VzDaemonKit

@Test func routerPlansKeepSameNamedProjectNetworksSeparate() throws {
    let networks = [
        NetworkRecord(name: "lan", id: "a/lan", cidr: "10.80.0.0/24", project: "a"),
        NetworkRecord(name: "dmz", id: "a/dmz", cidr: "10.81.0.0/24", project: "a"),
        NetworkRecord(name: "lan", id: "b/lan", cidr: "10.90.0.0/24", project: "b"),
    ]
    let attachments = [
        NetworkAttachmentRecord(
            vmID: "a/router", networkName: "lan", networkID: "a/lan",
            ip: "10.80.0.2", project: "a"
        ),
        NetworkAttachmentRecord(
            vmID: "a/router", networkName: "dmz", networkID: "a/dmz",
            ip: "10.81.0.2", project: "a"
        ),
        NetworkAttachmentRecord(
            vmID: "b/router", networkName: "lan", networkID: "b/lan",
            ip: "10.90.0.2", project: "b"
        ),
    ]
    let plan = try RouterPlan(
        vmID: "a/router", networkRecords: networks, attachments: attachments
    )
    #expect(Set(plan.networks.map(\.cidr)) == ["10.80.0.0/24", "10.81.0.0/24"])
    #expect(Set(plan.networks.map(\.name)) == ["lan", "dmz"])
    var mismatched = attachments
    mismatched[0].networkID = "b/lan"
    #expect(throws: RouteApplyError.self) {
        try RouterPlan(vmID: "a/router", networkRecords: networks, attachments: mismatched)
    }
    #expect(throws: RouteApplyError.self) {
        try RouterPlan(
            vmID: "a/router", networkRecords: networks + [networks[0]],
            attachments: attachments
        )
    }
}

@Test func dockerRoutesDoNotCrossSameNamedProjectParents() {
    let networks = [
        NetworkRecord(name: "lan", id: "a/lan", cidr: "10.80.0.0/24", project: "a"),
        NetworkRecord(name: "lan", id: "b/lan", cidr: "10.90.0.0/24", project: "b"),
        NetworkRecord(
            name: "containers", id: "b/containers", cidr: "10.91.0.0/24",
            backend: "docker", project: "b"
        ),
    ]
    let attachments = [
        NetworkAttachmentRecord(
            vmID: "a/router", networkName: "lan", networkID: "a/lan",
            ip: "10.80.0.2", project: "a"
        ),
        NetworkAttachmentRecord(
            vmID: "b/router", networkName: "lan", networkID: "b/lan",
            ip: "10.90.0.2", project: "b"
        ),
        NetworkAttachmentRecord(
            vmID: "b/docker", networkName: "lan", networkID: "b/lan",
            ip: "10.90.0.10", project: "b"
        ),
        NetworkAttachmentRecord(
            vmID: "b/docker", networkName: "containers", networkID: "b/containers",
            ip: "10.91.0.2", project: "b"
        ),
    ]
    #expect(DockerBackendRoutes.staticRoutes(
        forRouter: "a/router", networks: networks, attachments: attachments
    ).isEmpty)
    #expect(DockerBackendRoutes.staticRoutes(
        forRouter: "b/router", networks: networks, attachments: attachments
    ) == [StaticRoute(destination: "10.91.0.0/24", via: "10.90.0.10")])
}

@Test func routerPlanRequiresTwoDotTwoAttachments() throws {
    let networks = [
        NetworkRecord(name: "dmz", cidr: "10.80.0.0/24"),
        NetworkRecord(name: "lan", cidr: "10.90.0.0/24"),
    ]
    let attachments = [
        NetworkAttachmentRecord(vmID: "router", networkName: "dmz", ip: "10.80.0.2"),
        NetworkAttachmentRecord(vmID: "router", networkName: "lan", ip: "10.90.0.2"),
    ]

    let plan = try RouterPlan(
        vmID: "router",
        networkRecords: networks,
        attachments: attachments
    )

    #expect(plan.networks.map(\.address) == ["10.80.0.2", "10.90.0.2"])
    #expect(IPv4CIDR.gateway(for: networks[0].cidr) == "10.80.0.254")
    #expect(IPv4CIDR.router(for: networks[0].cidr) == "10.80.0.2")
}

@Test func routerPlanRejectsGuestRangeAddressAndSingleNIC() {
    let networks = [
        NetworkRecord(name: "dmz", cidr: "10.80.0.0/24"),
        NetworkRecord(name: "lan", cidr: "10.90.0.0/24"),
    ]
    #expect(throws: RouteApplyError.self) {
        try RouterPlan(
            vmID: "router",
            networkRecords: networks,
            attachments: [
                NetworkAttachmentRecord(
                    vmID: "router",
                    networkName: "dmz",
                    ip: "10.80.0.10"
                ),
                NetworkAttachmentRecord(
                    vmID: "router",
                    networkName: "lan",
                    ip: "10.90.0.2"
                ),
            ]
        )
    }
    #expect(throws: RouteApplyError.self) {
        try RouterPlan(
            vmID: "router",
            networkRecords: networks,
            attachments: [
                NetworkAttachmentRecord(
                    vmID: "router",
                    networkName: "dmz",
                    ip: "10.80.0.2"
                ),
            ]
        )
    }
}

@Test func routerPlanRendersDefaultDenyAndExplicitAllows() throws {
    let plan = try RouterPlan(
        vmID: "router",
        networks: [
            RouterNetwork(name: "dmz", cidr: "10.80.0.0/24", address: "10.80.0.2"),
            RouterNetwork(name: "lan", cidr: "10.90.0.0/24", address: "10.90.0.2"),
        ],
        policies: [
            ForwardPolicy(
                name: "dmz-default",
                network: "dmz",
                forward: "deny-all",
                allow: [
                    PolicyAllow(to: "lan", proto: "tcp", ports: [5432]),
                    PolicyAllow(to: "dmz", proto: "icmp"),
                ]
            ),
        ]
    )

    #expect(plan.nftables.contains("policy drop"))
    #expect(plan.nftables.contains("ct state established,related accept"))
    #expect(plan.nftables.contains("tcp dport 5432 accept"))
    #expect(plan.nftables.contains("ip protocol icmp accept"))
    #expect(plan.rules.count == 2)
}

@Test func routerPlanRendersInternetAllowAndMasquerade() throws {
    let plan = try RouterPlan(
        vmID: "router",
        networks: [
            RouterNetwork(
                name: "lan",
                cidr: "10.90.0.0/24",
                address: "10.90.0.2",
                natEgress: false
            ),
            RouterNetwork(
                name: "wan",
                cidr: "10.80.0.0/24",
                address: "10.80.0.2",
                natEgress: true
            ),
        ],
        policies: [
            ForwardPolicy(
                name: "lan-out",
                network: "lan",
                forward: "deny-all",
                allow: [PolicyAllow(to: "internet", proto: "tcp", ports: [443])]
            ),
        ]
    )
    #expect(plan.nftables.contains("ip daddr != { 10.0.0.0/8"))
    #expect(plan.nftables.contains("tcp dport 443 accept"))
    #expect(plan.nftables.contains("masquerade comment \"vzctl:internet\""))
    #expect(plan.rules.first?.to == "internet")
}

@Test func routerPlanInternetWithoutNatEgressForwardsWithoutMasquerade() throws {
    let plan = try RouterPlan(
        vmID: "router",
        networks: [
            RouterNetwork(
                name: "lan",
                cidr: "10.90.0.0/24",
                address: "10.90.0.2",
                natEgress: false
            ),
            RouterNetwork(
                name: "dmz",
                cidr: "10.80.0.0/24",
                address: "10.80.0.2",
                natEgress: false
            ),
        ],
        policies: [
            ForwardPolicy(
                name: "forward-only",
                network: "lan",
                forward: "deny-all",
                allow: [PolicyAllow(to: "internet", proto: "tcp", ports: [80])]
            ),
        ]
    )
    #expect(plan.nftables.contains("tcp dport 80 accept"))
    #expect(!plan.nftables.contains("masquerade"))
}

@Test func routerPlanRejectsUnknownNetworksAndInvalidPorts() {
    #expect(throws: RouteApplyError.self) {
        try RouterPlan(
            vmID: "router",
            networks: [
                RouterNetwork(name: "dmz", cidr: "10.80.0.0/24", address: "10.80.0.2"),
                RouterNetwork(name: "lan", cidr: "10.90.0.0/24", address: "10.90.0.2"),
            ],
            policies: [
                ForwardPolicy(
                    name: "bad",
                    network: "dmz",
                    forward: "deny-all",
                    allow: [PolicyAllow(to: "missing", proto: "tcp", ports: [0])]
                ),
            ]
        )
    }
}

@Test func forwardPolicyViaMatchesConfigKeyAndRuntimeID() {
    #expect(ForwardPolicy.matchesVia(vmID: "router", via: "router"))
    #expect(ForwardPolicy.matchesVia(vmID: "edge-dmz/router", via: "router"))
    #expect(ForwardPolicy.matchesVia(vmID: "edge-dmz/router", via: "edge-dmz/router"))
    #expect(!ForwardPolicy.matchesVia(vmID: "edge-dmz/router", via: "docker"))
    #expect(!ForwardPolicy.matchesVia(vmID: "edge-dmz/docker", via: "router"))

    let policy = ForwardPolicy(
        name: "lan-to-internet",
        network: "lan",
        forward: "deny-all",
        allow: [PolicyAllow(to: "internet", proto: "tcp", ports: [443])],
        via: "router"
    )
    if case let .object(json) = policy.json, case let .string(via) = json["via"] {
        #expect(via == "router")
    } else {
        #expect(Bool(false), "expected via in policy json")
    }
}
