import Darwin
import Foundation
import Testing
import VzDaemonKit

@testable import VzEdge

@Test func dnsServerBindsHighGuestPortWithoutHelper() throws {
    let configuration = DNSConfiguration(
        hostAddress: "127.0.0.1",
        hostPort: 18_353,
        guestPort: 18_354,
        ttl: 15,
        upstream: "system"
    )
    let server = DNSServer(configuration: configuration)
    defer { server.shutdown() }

    let health = server.reload(
        snapshot: NetworkSnapshot(
            networks: [
                NetworkRecord(
                    name: "dmz",
                    cidr: "10.80.0.0/24",
                    project: "edge-dmz",
                    runtimeState: "active"
                ),
            ],
            attachments: []
        )
    )
    // Guest .0:18354 may fail with EADDRNOTAVAIL if bridge absent; host loopback must work.
    #expect(health.listeners.contains("127.0.0.1:18353"))
    #expect(health.upstream == "system")
}

@Test func dnsServerSurvivesRepeatedReload() throws {
    let configuration = DNSConfiguration(
        hostAddress: "127.0.0.1",
        hostPort: 18_356,
        guestPort: 18_357,
        ttl: 15,
        upstream: "system"
    )
    let server = DNSServer(configuration: configuration)
    defer { server.shutdown() }
    server.setIngressHostServices(hosts: ["web.svc.edge-dmz.vz.test"])
    let snapshot = NetworkSnapshot(networks: [], attachments: [])

    #expect(server.reload(snapshot: snapshot).ok)
    #expect(server.reload(snapshot: snapshot).ok)

    let query = dnsQuery("web.svc.edge-dmz.vz.test")
    let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard descriptor >= 0 else {
        Issue.record("probe socket failed")
        return
    }
    defer { Darwin.close(descriptor) }

    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(18_356).bigEndian
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    #expect(connected == 0)
    let sent = query.withUnsafeBytes { bytes in
        Darwin.send(descriptor, bytes.baseAddress, query.count, 0)
    }
    #expect(sent == query.count)

    var timeout = timeval(tv_sec: 1, tv_usec: 0)
    setsockopt(
        descriptor,
        SOL_SOCKET,
        SO_RCVTIMEO,
        &timeout,
        socklen_t(MemoryLayout<timeval>.size)
    )
    var buffer = [UInt8](repeating: 0, count: 512)
    let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
    #expect(count >= 12)
    #expect(aRecords(in: Data(buffer.prefix(count))) == ["127.0.0.1"])
}

@Test func dnsServerRespondsToBurstyHostQueries() throws {
    let configuration = DNSConfiguration(
        hostAddress: "127.0.0.1",
        hostPort: 18_358,
        guestPort: 18_359,
        ttl: 15,
        upstream: "system"
    )
    let server = DNSServer(configuration: configuration)
    defer { server.shutdown() }
    server.setIngressHostServices(hosts: ["web.svc.edge-dmz.vz.test"])
    #expect(server.reload(snapshot: NetworkSnapshot(networks: [], attachments: [])).ok)

    let query = dnsQuery("web.svc.edge-dmz.vz.test")
    let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard descriptor >= 0 else {
        Issue.record("probe socket failed")
        return
    }
    defer { Darwin.close(descriptor) }

    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(18_358).bigEndian
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    #expect(connected == 0)

    var timeout = timeval(tv_sec: 1, tv_usec: 0)
    setsockopt(
        descriptor,
        SOL_SOCKET,
        SO_RCVTIMEO,
        &timeout,
        socklen_t(MemoryLayout<timeval>.size)
    )

    for _ in 0 ..< 20 {
        let sent = query.withUnsafeBytes { bytes in
            Darwin.send(descriptor, bytes.baseAddress, query.count, 0)
        }
        #expect(sent == query.count)
        var buffer = [UInt8](repeating: 0, count: 512)
        let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
        #expect(count >= 12)
        #expect(aRecords(in: Data(buffer.prefix(count))) == ["127.0.0.1"])
    }
}

@Test func dnsConfigurationRedirectsOnlyPrivilegedGuestPortByDefault() {
    let production = DNSConfiguration.environment(["VZCTL_DNS_GUEST_PORT": "53"])
    let development = DNSConfiguration.environment(["VZCTL_DNS_GUEST_PORT": "15353"])
    let overridden = DNSConfiguration.environment([
        "VZCTL_DNS_GUEST_PORT": "53",
        "VZCTL_DNS_GUEST_BACKEND_PORT": "16053",
    ])

    #expect(production.guestBackendPort == DnsBind.defaultGuestDNSBackendPort)
    #expect(development.guestBackendPort == 15_353)
    #expect(overridden.guestBackendPort == 16_053)
}

@Test func hostServicesUseSplitHorizonAddresses() {
    let snapshot = NetworkSnapshot(
        networks: [
            NetworkRecord(
                name: "dmz",
                cidr: "10.80.0.0/24",
                project: "edge-dmz"
            ),
        ],
        attachments: [
            NetworkAttachmentRecord(
                vmID: "web",
                networkName: "dmz",
                ip: "10.80.0.10",
                project: "edge-dmz"
            ),
        ]
    )

    let zone = DNSZoneBuilder.build(
        snapshot: snapshot,
        ttl: 15,
        hostServices: ["auth.svc.edge-dmz.vz.test", "web.svc.edge-dmz.vz.test"]
    )

    #expect(zone.addresses(for: "auth.svc.edge-dmz.vz.test", horizon: .host) == ["127.0.0.1"])
    #expect(zone.addresses(for: "auth.svc.edge-dmz.vz.test", horizon: guestHorizon()) == ["10.80.0.253"])
    #expect(zone.addresses(for: "web.dmz.edge-dmz.vz.test", horizon: guestHorizon()) == ["10.80.0.10"])
}

@Test func ingressGuestAddressesOverrideBridgeAlias() {
    let snapshot = NetworkSnapshot(
        networks: [
            NetworkRecord(
                name: "core",
                cidr: "10.90.0.0/24",
                project: "neti"
            ),
            NetworkRecord(
                name: "external",
                cidr: "10.91.0.0/24",
                project: "neti"
            ),
        ],
        attachments: [
            NetworkAttachmentRecord(
                vmID: "main-node",
                networkName: "core",
                ip: "10.90.0.2",
                project: "neti"
            ),
            NetworkAttachmentRecord(
                vmID: "main-node",
                networkName: "external",
                ip: "10.91.0.2",
                project: "neti"
            ),
        ]
    )

    let zone = DNSZoneBuilder.build(
        snapshot: snapshot,
        ttl: 15,
        hostServices: ["main-node.svc.neti.vz.test"],
        ingressGuestAddresses: [
            "main-node.svc.neti.vz.test": [
                "core": "10.90.0.2",
                "external": "10.91.0.2",
            ],
        ]
    )

    #expect(zone.addresses(for: "main-node.svc.neti.vz.test", horizon: .host) == ["127.0.0.1"])
    #expect(zone.addresses(
        for: "main-node.svc.neti.vz.test",
        horizon: guestHorizon(network: "core", project: "neti", gateway: "10.90.0.254")
    ) == ["10.90.0.2"])
    #expect(zone.addresses(
        for: "main-node.svc.neti.vz.test",
        horizon: guestHorizon(network: "external", project: "neti", gateway: "10.91.0.254")
    ) == ["10.91.0.2"])
}

@Test func hostServiceWireResponseHonorsHorizonParameter() {
    let server = DNSServer(configuration: DNSConfiguration(
        hostAddress: "127.0.0.1",
        hostPort: 0,
        guestPort: 0,
        ttl: 15,
        upstream: "127.0.0.1:9"
    ))
    defer { server.shutdown() }
    server.setIngressHostServices(hosts: ["web.svc.edge-dmz.vz.test"])
    _ = server.reload(snapshot: NetworkSnapshot(
        networks: [
            NetworkRecord(name: "dmz", cidr: "10.80.0.0/24", project: "edge-dmz"),
            NetworkRecord(name: "lan", cidr: "10.90.0.0/24", natEgress: false, project: "edge-dmz"),
        ],
        attachments: [
            NetworkAttachmentRecord(
                vmID: "web",
                networkName: "dmz",
                ip: "10.80.0.10",
                project: "edge-dmz"
            ),
        ]
    ))
    let query = dnsQuery("web.svc.edge-dmz.vz.test")

    let hostIps = aRecords(in: server.response(for: query, horizon: .host))
    let dmzIps = aRecords(in: server.response(for: query, horizon: guestHorizon()))
    let lanIps = aRecords(in: server.response(
        for: query,
        horizon: guestHorizon(network: "lan", gateway: "10.90.0.254")
    ))
    let foreign = server.response(
        for: query,
        horizon: guestHorizon(project: "another-project")
    )

    #expect(hostIps == ["127.0.0.1"])
    #expect(dmzIps == ["10.80.0.253"])
    #expect(lanIps == ["10.90.0.253"])
    #expect(dnsResponseCode(foreign) == 3)
}

@Test func hostServicesSkipDockerBackendGateways() {
    let snapshot = NetworkSnapshot(
        networks: [
            NetworkRecord(
                name: "dmz",
                cidr: "10.80.0.0/24",
                project: "edge-dmz"
            ),
            NetworkRecord(
                name: "lan",
                cidr: "10.90.0.0/24",
                natEgress: false,
                project: "edge-dmz"
            ),
            NetworkRecord(
                name: "containers",
                cidr: "10.95.0.0/24",
                natEgress: false,
                backend: NetworkRecord.backendDocker,
                project: "edge-dmz"
            ),
        ],
        attachments: [
            NetworkAttachmentRecord(
                vmID: "web",
                networkName: "dmz",
                ip: "10.80.0.10",
                project: "edge-dmz"
            ),
        ]
    )

    let zone = DNSZoneBuilder.build(
        snapshot: snapshot,
        ttl: 15,
        hostServices: ["web.svc.edge-dmz.vz.test"]
    )

    #expect(zone.addresses(for: "web.svc.edge-dmz.vz.test", horizon: .host) == [
        "127.0.0.1",
    ])
    #expect(zone.addresses(for: "web.svc.edge-dmz.vz.test", horizon: guestHorizon()) == ["10.80.0.253"])
    #expect(zone.addresses(
        for: "web.svc.edge-dmz.vz.test",
        horizon: guestHorizon(network: "lan", gateway: "10.90.0.254")
    ) == ["10.90.0.253"])
}

@Test func zoneBuilderCreatesVMARecordFromActualAttachments() {
    let snapshot = NetworkSnapshot(
        networks: [
            NetworkRecord(
                name: "dmz",
                cidr: "10.80.0.0/24",
                project: "edge-dmz"
            ),
        ],
        attachments: [
            NetworkAttachmentRecord(
                vmID: "web",
                networkName: "dmz",
                ip: "10.80.0.10"
            ),
        ]
    )

    let zone = DNSZoneBuilder.build(snapshot: snapshot, ttl: 15)

    #expect(zone.zones == ["edge-dmz.vz.test"])
    #expect(zone.addresses(for: "web.dmz.edge-dmz.vz.test.", horizon: guestHorizon()) == ["10.80.0.10"])
    #expect(zone.ttl == 15)
}

@Test func zoneBuilderUsesBasenameForNamespacedVmIDs() {
    let snapshot = NetworkSnapshot(
        networks: [
            NetworkRecord(
                name: "dmz",
                cidr: "10.80.0.0/24",
                project: "edge-dmz"
            ),
        ],
        attachments: [
            NetworkAttachmentRecord(
                vmID: "edge-dmz/web",
                networkName: "dmz",
                ip: "10.80.0.10",
                project: "edge-dmz"
            ),
        ]
    )

    let zone = DNSZoneBuilder.build(snapshot: snapshot, ttl: 15)

    #expect(zone.addresses(for: "web.dmz.edge-dmz.vz.test", horizon: guestHorizon()) == ["10.80.0.10"])
    #expect(zone.addresses(for: "edge-dmz/web.dmz.edge-dmz.vz.test", horizon: guestHorizon()) == nil)
    #expect(DNSZoneBuilder.vmDNSLabel("edge-dmz/web") == "web")
    #expect(DNSZoneBuilder.vmDNSLabel("web") == "web")
}

@Test func vmAndContainerDNSProvidesFQDNWildcardShortAndPTR() {
    let snapshot = NetworkSnapshot(
        networks: [
            NetworkRecord(
                name: "dmz",
                cidr: "10.80.0.0/24",
                project: "shop",
                stack: "platform:shop"
            ),
            NetworkRecord(
                name: "lan",
                cidr: "10.90.0.0/24",
                project: "shop",
                stack: "platform:shop"
            ),
        ],
        attachments: [
            NetworkAttachmentRecord(
                vmID: "shop/web",
                networkName: "dmz",
                ip: "10.80.0.10",
                project: "shop",
                stack: "platform:shop"
            ),
        ]
    )
    let zone = DNSZoneBuilder.build(
        snapshot: snapshot,
        ttl: 15,
        runtimeRecords: [
            DNSRuntimeRecord(
                name: "api",
                network: "containers",
                listenerNetwork: "dmz",
                stack: "shop",
                project: "shop",
                ip: "10.95.0.10"
            ),
        ]
    )
    let dmz = DNSHorizon.guest(DNSGuestContext(
        network: "dmz", project: "shop", stack: "shop",
        gateway: "10.80.0.254", hostService: "10.80.0.253"
    ))
    let lan = DNSHorizon.guest(DNSGuestContext(
        network: "lan", project: "shop", stack: "shop",
        gateway: "10.90.0.254", hostService: "10.90.0.253"
    ))

    #expect(zone.addresses(for: "web.dmz.shop.vz.test", horizon: .host) == ["10.80.0.10"])
    #expect(zone.addresses(for: "metrics.web.dmz.shop.vz.test", horizon: .host) == ["10.80.0.10"])
    #expect(zone.addresses(for: "web", horizon: dmz) == ["10.80.0.10"])
    #expect(zone.addresses(for: "web", horizon: .host) == nil)
    #expect(zone.addresses(for: "web", horizon: lan) == nil)
    #expect(zone.addresses(for: "api.containers.shop.vz.test", horizon: .host) == ["10.95.0.10"])
    #expect(zone.addresses(for: "x.api.containers.shop.vz.test", horizon: dmz) == ["10.95.0.10"])
    #expect(zone.addresses(for: "api", horizon: dmz) == ["10.95.0.10"])
    #expect(zone.ptrNames(for: "10.0.80.10.in-addr.arpa") == ["web.dmz.shop.vz.test"])
    #expect(zone.ptrNames(for: "10.0.95.10.in-addr.arpa") == ["api.containers.shop.vz.test"])
}

@Test func ptrWireResponseContainsCanonicalMachineName() {
    let server = DNSServer(configuration: DNSConfiguration(
        hostAddress: "127.0.0.1", hostPort: 0, guestPort: 0,
        ttl: 15, upstream: "127.0.0.1:9"
    ))
    defer { server.shutdown() }
    _ = server.reload(snapshot: NetworkSnapshot(
        networks: [
            NetworkRecord(
                name: "dmz", cidr: "10.80.0.0/24", project: "shop",
                stack: "platform:shop"
            ),
        ],
        attachments: [
            NetworkAttachmentRecord(
                vmID: "shop/web", networkName: "dmz", ip: "10.80.0.10",
                project: "shop", stack: "platform:shop"
            ),
        ]
    ))

    let response = server.response(for: dnsQuery("10.0.80.10.in-addr.arpa", type: 12))

    #expect(read16(response, 6) == 1)
    #expect(response.suffix(encodedDNSName("web.dmz.shop.vz.test").count)
        == encodedDNSName("web.dmz.shop.vz.test"))
}

@Test func unknownReverseInsideHypernetworkIsNxdomainNotServfail() {
    let server = DNSServer(
        configuration: DNSConfiguration(
            hostAddress: "127.0.0.1", hostPort: 0, guestPort: 0,
            ttl: 15, upstream: "system"
        ),
        systemResolve: { _, _ in nil }
    )
    defer { server.shutdown() }
    _ = server.reload(snapshot: NetworkSnapshot(
        networks: [
            NetworkRecord(name: "dmz", cidr: "10.80.0.0/24", project: "edge-dmz"),
        ],
        attachments: []
    ))

    let response = server.response(
        for: dnsQuery("199.0.80.10.in-addr.arpa", type: 12),
        horizon: guestHorizon()
    )

    #expect(dnsResponseCode(response) == 3)
    #expect(read16(response, 2) & 0x0400 == 0x0400)
    // Negative answers carry a synthetic SOA for negative caching.
    #expect(read16(response, 8) == 1)
}

@Test func guestReverseOutsideHypernetworkForwardsUpstream() {
    let canned = Data([0xDE, 0xAD, 0xBE, 0xEF, 0, 0, 0, 0, 0, 0, 0, 0])
    let server = DNSServer(
        configuration: DNSConfiguration(
            hostAddress: "127.0.0.1", hostPort: 0, guestPort: 0,
            ttl: 15, upstream: "system"
        ),
        systemResolve: { _, _ in canned }
    )
    defer { server.shutdown() }
    _ = server.reload(snapshot: NetworkSnapshot(
        networks: [
            NetworkRecord(name: "dmz", cidr: "10.80.0.0/24", project: "edge-dmz"),
        ],
        attachments: []
    ))

    let external = server.response(
        for: dnsQuery("8.8.8.8.in-addr.arpa", type: 12),
        horizon: guestHorizon()
    )
    let internalUnknown = server.response(
        for: dnsQuery("199.0.80.10.in-addr.arpa", type: 12),
        horizon: guestHorizon()
    )

    #expect(external == canned)
    #expect(dnsResponseCode(internalUnknown) == 3)
}

@Test func hostReverseStaysLocallyAuthoritativeAsLoopGuard() {
    let server = DNSServer(
        configuration: DNSConfiguration(
            hostAddress: "127.0.0.1", hostPort: 0, guestPort: 0,
            ttl: 15, upstream: "system"
        ),
        systemResolve: { _, _ in
            Issue.record("host reverse query must not reach the system resolver")
            return nil
        }
    )
    defer { server.shutdown() }

    let response = server.response(
        for: dnsQuery("8.8.8.8.in-addr.arpa", type: 12),
        horizon: .host
    )

    #expect(dnsResponseCode(response) == 3)
    #expect(read16(response, 2) & 0x0400 == 0x0400)
}

@Test func reverseZonesAreOctetAlignedPerCIDR() {
    #expect(DNSZoneBuilder.reverseZones(forCIDR: "10.0.80.0/24") == ["80.0.10.in-addr.arpa"])
    #expect(DNSZoneBuilder.reverseZones(forCIDR: "10.80.0.0/16") == ["80.10.in-addr.arpa"])
    #expect(DNSZoneBuilder.reverseZones(forCIDR: "10.0.80.0/23") == [
        "80.0.10.in-addr.arpa",
        "81.0.10.in-addr.arpa",
    ])
    // Longer-than-/24 prefixes claim the enclosing /24 zone.
    #expect(DNSZoneBuilder.reverseZones(forCIDR: "192.168.64.0/30") == ["64.168.192.in-addr.arpa"])
    #expect(DNSZoneBuilder.reverseZones(forCIDR: "not-a-cidr") == [])
}

@Test func ipv4LiteralAQueryAnswersTheAddressWithoutUpstream() {
    let server = DNSServer(
        configuration: DNSConfiguration(
            hostAddress: "127.0.0.1", hostPort: 0, guestPort: 0,
            ttl: 15, upstream: "system"
        ),
        systemResolve: { _, _ in nil }
    )
    defer { server.shutdown() }

    let response = server.response(
        for: dnsQuery("192.168.171.199"),
        horizon: guestHorizon()
    )

    #expect(dnsResponseCode(response) == 0)
    #expect(aRecords(in: response) == ["192.168.171.199"])
}

@Test func attachmentProjectOverridesNetworkAndServicesReturnAllBackends() {
    let snapshot = NetworkSnapshot(
        networks: [
            NetworkRecord(
                name: "lan",
                cidr: "10.90.0.0/24",
                labels: [DNSZoneBuilder.serviceLabel: "metrics"],
                project: "fallback"
            ),
        ],
        attachments: [
            NetworkAttachmentRecord(
                vmID: "api-1",
                networkName: "lan",
                ip: "10.90.0.10",
                labels: [DNSZoneBuilder.serviceLabel: "api, metrics"],
                project: "shop"
            ),
            NetworkAttachmentRecord(
                vmID: "api-2",
                networkName: "lan",
                ip: "10.90.0.11",
                labels: [DNSZoneBuilder.serviceLabel: "api"],
                project: "shop"
            ),
        ]
    )

    let zone = DNSZoneBuilder.build(snapshot: snapshot, ttl: 5)

    #expect(zone.addresses(for: "api-1.lan.shop.vz.test", horizon: guestHorizon(project: "shop")) == ["10.90.0.10"])
    #expect(zone.addresses(for: "api.svc.shop.vz.test", horizon: guestHorizon(project: "shop")) == [
        "10.90.0.10",
        "10.90.0.11",
    ])
    #expect(zone.addresses(for: "metrics.svc.shop.vz.test", horizon: guestHorizon(project: "shop")) == ["10.90.0.10"])
    #expect(zone.addresses(for: "api-1.lan.fallback.vz.test", horizon: guestHorizon()) == nil)
}

@Test func zoneBuilderSkipsOrphanedNetworksAndInvalidDNSLabels() {
    let snapshot = NetworkSnapshot(
        networks: [
            NetworkRecord(
                name: "dmz",
                cidr: "10.80.0.0/24",
                project: "edge",
                runtimeState: "orphaned"
            ),
            NetworkRecord(
                name: "bad_name",
                cidr: "10.81.0.0/24",
                project: "edge"
            ),
        ],
        attachments: [
            NetworkAttachmentRecord(vmID: "web", networkName: "dmz", ip: "10.80.0.10"),
            NetworkAttachmentRecord(
                vmID: "web",
                networkName: "bad_name",
                ip: "10.81.0.10"
            ),
        ]
    )

    let zone = DNSZoneBuilder.build(snapshot: snapshot, ttl: 1)

    #expect(zone.records.isEmpty)
    #expect(zone.ttl == 5)
}

@Test func zoneBuilderClampsTTLToAlphaRange() {
    let empty = NetworkSnapshot(networks: [], attachments: [])

    #expect(DNSZoneBuilder.build(snapshot: empty, ttl: 4).ttl == 5)
    #expect(DNSZoneBuilder.build(snapshot: empty, ttl: 31).ttl == 30)
}

@Test func authoritativeWireResponseContainsARecordAndTTL() {
    let server = DNSServer(configuration: DNSConfiguration(
        hostAddress: "127.0.0.1",
        hostPort: 0,
        guestPort: 0,
        ttl: 12,
        upstream: "127.0.0.1:9"
    ))
    defer { server.shutdown() }
    _ = server.reload(snapshot: NetworkSnapshot(
        networks: [
            NetworkRecord(name: "dmz", cidr: "10.80.0.0/24", project: "edge"),
        ],
        attachments: [
            NetworkAttachmentRecord(
                vmID: "web",
                networkName: "dmz",
                ip: "10.80.0.10"
            ),
        ]
    ))
    let query = dnsQuery("web.dmz.edge.vz.test")

    let response = server.response(for: query)
    let answerOffset = query.count + 6

    #expect(read16(response, 2) & 0x8400 == 0x8400)
    #expect(read16(response, 6) == 1)
    #expect(read32(response, answerOffset) == 12)
    #expect(Array(response.suffix(4)) == [10, 80, 0, 10])
}

@Test func externalQueriesAreForwardedUnchangedToConfiguredUpstream() throws {
    let upstream = try UDPFixture()
    defer { upstream.close() }
    upstream.replyOnce()
    let server = DNSServer(configuration: DNSConfiguration(
        hostAddress: "127.0.0.1",
        hostPort: 0,
        guestPort: 0,
        ttl: 15,
        upstream: "127.0.0.1:\(upstream.port)"
    ))
    defer { server.shutdown() }
    let query = dnsQuery("example.com")

    let response = server.response(for: query)

    #expect(read16(response, 0) == 0x1234)
    #expect(read16(response, 2) & 0x8080 == 0x8080)
}

@Test func systemResolverResponsePreservesQuestionAndRecordTTL() {
    let query = dnsQuery("example.com")
    let response = SystemDNSResolver.response(
        request: query,
        question: DNSQuestion(
            name: "example.com",
            type: 1,
            dnsClass: 1,
            endOffset: query.count
        ),
        records: [SystemDNSRecord(
            name: "example.com.",
            type: 1,
            dnsClass: 1,
            ttl: 42,
            rdata: Data([192, 0, 2, 1])
        )]
    )
    #expect(read16(response, 4) == 1)
    #expect(read16(response, 6) == 1)
    #expect(response.suffix(4) == Data([192, 0, 2, 1]))
}

@Test func systemResolverPreservesCNAMEChainOwnersAndTerminalAddresses() throws {
    let name = "files.pythonhosted.org"
    let intermediate = "python.map.fastly.net"
    let terminal = "dualstack.python.map.fastly.net"
    for type: UInt16 in [1, 28] {
        let query = dnsQuery(name, type: type)
        let address = type == 1 ? Data([192, 0, 2, 10])
            : Data([0x20, 0x01, 0x0d, 0xb8] + [UInt8](repeating: 0, count: 11) + [1])
        let records = [
            SystemDNSRecord(name: name + ".", type: 5, dnsClass: 1, ttl: 42,
                            rdata: dnsWireName(intermediate)),
            SystemDNSRecord(name: intermediate + ".", type: 5, dnsClass: 1, ttl: 31,
                            rdata: dnsWireName(terminal)),
            SystemDNSRecord(name: terminal + ".", type: type, dnsClass: 1, ttl: 17,
                            rdata: address),
        ]
        let response = SystemDNSResolver.response(
            request: query,
            question: DNSQuestion(name: name, type: type, dnsClass: 1, endOffset: query.count),
            records: records
        )
        #expect(read16(response, 0) == 0x1234)
        #expect(read16(response, 2) & 0x800F == 0x8000)
        #expect(read16(response, 6) == 3)
        #expect(response[12..<query.count] == query[12..<query.count])
        var offset = query.count
        for expected in records {
            let owner = try dnsAnswerOwner(response, offset: &offset)
            #expect(owner == String(expected.name.dropLast()))
            #expect(read16(response, offset) == expected.type)
            #expect(read16(response, offset + 2) == expected.dnsClass)
            #expect(read32(response, offset + 4) == expected.ttl)
            let length = Int(read16(response, offset + 8))
            offset += 10
            #expect(length == expected.rdata.count)
            #expect(response[offset..<(offset + length)] == expected.rdata)
            offset += length
        }
        #expect(offset == response.count)
    }
}

@Test func systemResolverOwnerEncodingPreservesEscapesAndWireLimits() {
    let longest = [63, 63, 63, 61].map { String(repeating: "a", count: $0) }.joined(separator: ".")
    let fixtures: [(String, Data)] = [
        ("example.com", dnsWireName("example.com")),
        ("example.com.", dnsWireName("example.com")),
        (".", Data([0])),
        (#"a\.b.\\.\120\000\255.example."#,
         Data([3, 97, 46, 98, 1, 92, 3, 120, 0, 255]) + dnsWireName("example")),
        (#"\q.example."#, dnsWireName("q.example")),
        (#"a\12.example"#, dnsWireName("a12.example")),
        (#"a\999.example"#, dnsWireName("a999.example")),
        (#"a\1x2.example"#, dnsWireName("a1x2.example")),
        ("täst.example.", dnsWireName("täst.example")),
        (longest, dnsWireName(longest)),
        (longest + ".", dnsWireName(longest)),
    ]
    let query = dnsQuery("example.com")
    for (owner, wire) in fixtures {
        let packet = SystemDNSResolver.response(
            request: query,
            question: DNSQuestion(name: "example.com", type: 1, dnsClass: 1, endOffset: query.count),
            records: [SystemDNSRecord(name: owner, type: 1, dnsClass: 1, ttl: 1,
                                      rdata: Data([192, 0, 2, 1]))]
        )
        #expect(read16(packet, 2) & 0xF == 0)
        #expect(read16(packet, 6) == 1)
        #expect(packet[query.count..<(query.count + wire.count)] == wire)
    }
}

@Test func systemResolverMalformedOwnersFailWithoutPartialAnswers() {
    let longest = [63, 63, 63, 62].map { String(repeating: "a", count: $0) }.joined(separator: ".")
    let invalid = ["", "..", ".example", "a..example", "a..", "a\\", "a\0b", String(repeating: "a", count: 64),
                   String(repeating: "ä", count: 32), longest, longest + "."]
    let query = dnsQuery("example.com")
    let question = DNSQuestion(name: "example.com", type: 1, dnsClass: 1, endOffset: query.count)
    let valid = SystemDNSRecord(name: "example.com", type: 1, dnsClass: 1, ttl: 1,
                                rdata: Data([192, 0, 2, 1]))
    for owner in invalid {
        var bad = valid
        bad.name = owner
        let packet = SystemDNSResolver.response(request: query, question: question, records: [valid, bad])
        #expect(read16(packet, 2) & 0xF == 2)
        #expect(read16(packet, 6) == 0)
        #expect(packet.count == query.count)
        #expect(packet[12..<query.count] == query[12..<query.count])
    }
}

private func dnsWireName(_ name: String) -> Data {
    var wire = Data()
    for label in name.split(separator: ".") {
        wire.append(UInt8(label.utf8.count))
        wire.append(contentsOf: label.utf8)
    }
    wire.append(0)
    return wire
}

private func dnsAnswerOwner(_ packet: Data, offset: inout Int) throws -> String {
    var cursor = offset
    var labels: [String] = []
    var jumped = false
    var visited: Set<Int> = []
    while cursor < packet.count {
        guard visited.insert(cursor).inserted else { throw FixtureError.socket }
        let length = Int(packet[cursor])
        if length == 0 {
            if !jumped { offset = cursor + 1 }
            return labels.joined(separator: ".")
        }
        if length & 0xC0 == 0xC0 {
            guard cursor + 1 < packet.count else { throw FixtureError.socket }
            if !jumped { offset = cursor + 2 }
            cursor = ((length & 0x3F) << 8) | Int(packet[cursor + 1])
            jumped = true
            continue
        }
        guard length <= 63, cursor + 1 + length <= packet.count else { throw FixtureError.socket }
        labels.append(String(decoding: packet[(cursor + 1)..<(cursor + 1 + length)], as: UTF8.self))
        cursor += length + 1
    }
    throw FixtureError.socket
}

@Test func systemResolverSelectionCanChangeWithoutDNSRestart() {
    let fake = SwitchingSystemResolver()
    let server = DNSServer(
        configuration: DNSConfiguration(
            hostAddress: "127.0.0.1", hostPort: 0, guestPort: 0,
            ttl: 15, upstream: "system"
        ),
        systemResolve: { request, question in fake.resolve(request, question) }
    )
    defer { server.shutdown() }
    let query = dnsQuery("corp.example")
    #expect(aRecords(in: server.response(for: query)) == ["192.0.2.10"])

    fake.useVPNResolver()
    #expect(aRecords(in: server.response(for: query)) == ["10.20.30.40"])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["VZCTL_DNS_LAB"] == "1"))
func systemUpstreamLabResolvesExternalName() {
    let server = DNSServer(configuration: DNSConfiguration(
        hostAddress: "127.0.0.1",
        hostPort: 15_353,
        guestPort: 15_353,
        ttl: 15,
        upstream: "system"
    ))

    let response = server.response(for: dnsQuery("example.com"))

    #expect(read16(response, 2) & 0x800F == 0x8000)
    #expect(read16(response, 6) > 0)
}

private final class UDPFixture: @unchecked Sendable {
    let descriptor: Int32
    let port: UInt16

    init() throws {
        let socketDescriptor = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socketDescriptor >= 0 else { throw FixtureError.socket }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socketDescriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(socketDescriptor)
            throw FixtureError.bind
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let read = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(socketDescriptor, $0, &length)
            }
        }
        guard read == 0 else {
            Darwin.close(socketDescriptor)
            throw FixtureError.bind
        }
        descriptor = socketDescriptor
        port = UInt16(bigEndian: actual.sin_port)
    }

    func replyOnce() {
        DispatchQueue.global().async { [descriptor] in
            var buffer = [UInt8](repeating: 0, count: 512)
            var peer = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length)
                }
            }
            guard count >= 12 else { return }
            buffer[2] = 0x81
            buffer[3] = 0x80
            withUnsafePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    _ = Darwin.sendto(descriptor, &buffer, count, 0, $0, length)
                }
            }
        }
    }

    func close() {
        Darwin.close(descriptor)
    }
}

private final class SwitchingSystemResolver: @unchecked Sendable {
    private let lock = NSLock()
    private var address = Data([192, 0, 2, 10])

    func useVPNResolver() { lock.withLock { address = Data([10, 20, 30, 40]) } }

    func resolve(_ request: Data, _ question: DNSQuestion) -> Data {
        let rdata = lock.withLock { address }
        return SystemDNSResolver.response(
            request: request,
            question: question,
            records: [SystemDNSRecord(name: question.name, type: 1, dnsClass: 1, ttl: 15, rdata: rdata)]
        )
    }
}

private enum FixtureError: Error {
    case socket
    case bind
}

private func guestHorizon(
    network: String = "dmz",
    project: String? = "edge-dmz",
    gateway: String = "10.80.0.254"
) -> DNSHorizon {
    let prefix = gateway.split(separator: ".").dropLast().joined(separator: ".")
    return .guest(DNSGuestContext(
        network: network,
        project: project,
        stack: project,
        gateway: gateway,
        hostService: "\(prefix).253"
    ))
}

private func dnsResponseCode(_ response: Data) -> UInt8 {
    response.count >= 4 ? response[3] & 0x0F : 0xFF
}

private func dnsQuery(_ name: String, type: UInt16 = 1) -> Data {
    var data = Data([0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
    for label in name.split(separator: ".") {
        data.append(UInt8(label.utf8.count))
        data.append(contentsOf: label.utf8)
    }
    data.append(0)
    data.append(UInt8((type >> 8) & 0xFF))
    data.append(UInt8(type & 0xFF))
    data.append(contentsOf: [0, 1])
    return data
}

private func encodedDNSName(_ name: String) -> Data {
    var data = Data()
    for label in name.split(separator: ".") {
        data.append(UInt8(label.utf8.count))
        data.append(contentsOf: label.utf8)
    }
    data.append(0)
    return data
}

/// Extract A RDATA from an authoritative response (skips the question section).
private func aRecords(in response: Data) -> [String] {
    guard response.count >= 12 else { return [] }
    let questionCount = Int(read16(response, 4))
    let answerCount = Int(read16(response, 6))
    var offset = 12
    for _ in 0..<questionCount {
        while offset < response.count, response[offset] != 0 {
            let length = Int(response[offset])
            guard length < 0xC0 else {
                offset += 2
                break
            }
            offset += 1 + length
        }
        if offset < response.count, response[offset] == 0 { offset += 1 }
        offset += 4 // type + class
    }
    var ips: [String] = []
    for _ in 0..<answerCount {
        guard offset + 12 <= response.count else { break }
        if response[offset] & 0xC0 == 0xC0 {
            offset += 2
        } else {
            while offset < response.count, response[offset] != 0 {
                let length = Int(response[offset])
                offset += 1 + length
            }
            offset += 1
        }
        guard offset + 10 <= response.count else { break }
        let type = read16(response, offset)
        let rdlen = Int(read16(response, offset + 8))
        offset += 10
        guard offset + rdlen <= response.count else { break }
        if type == 1, rdlen == 4 {
            let bytes = Array(response[offset..<(offset + 4)])
            ips.append(bytes.map(String.init).joined(separator: "."))
        }
        offset += rdlen
    }
    return ips
}

private func read16(_ data: Data, _ offset: Int) -> UInt16 {
    UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
}

private func read32(_ data: Data, _ offset: Int) -> UInt32 {
    UInt32(data[offset]) << 24
        | UInt32(data[offset + 1]) << 16
        | UInt32(data[offset + 2]) << 8
        | UInt32(data[offset + 3])
}
