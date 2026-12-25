import Foundation
import VzDaemonKit

struct DNSZone: Equatable, Sendable {
    /// Guest-horizon A records (and shared VM records).
    let records: [String: [String]]
    /// Base names for `*.{host}.{network}.{stack}.vz.test` synthesis.
    let wildcardRecords: [String: [String]]
    /// Listener-scoped single-label names, keyed by `{stack}|{listener-network}`.
    let shortRecords: [String: [String: [String]]]
    /// Reverse IPv4 owner name → canonical host/container FQDN.
    let ptrRecords: [String: [String]]
    /// Host-horizon A records for ingress/OIDC names (loopback for Mac clients).
    let hostRecords: [String: [String]]
    /// Guest-horizon ingress overrides: host → listener network → backend VM IP.
    let ingressGuestAddresses: [String: [String: String]]
    /// Project ownership for host-managed ingress/OIDC names.
    let ingressProjects: [String: String]
    /// Octet-aligned reverse zones covering the hypernetwork CIDRs (guest
    /// horizon). PTR queries outside these zones are forwarded upstream.
    let reverseZones: Set<String>
    let zones: Set<String>
    let ttl: UInt32

    func addresses(for name: String, horizon: DNSHorizon) -> [String]? {
        let canonical = DNSZoneBuilder.canonicalName(name)
        if let ip = DNSZoneBuilder.ipv4Literal(canonical) {
            return [ip]
        }
        switch horizon {
        case .host:
            if let host = hostRecords[canonical] {
                return host
            }
            return records[canonical] ?? wildcardAddresses(for: canonical)
        case let .guest(context):
            if hostRecords[canonical] != nil {
                guard ingressProjects[canonical] == context.project else { return nil }
                if let networkIP = ingressGuestAddresses[canonical]?[context.network] {
                    return [networkIP]
                }
                return [context.hostService]
            }
            if let exact = records[canonical] ?? wildcardAddresses(for: canonical) {
                return exact
            }
            guard !canonical.contains(".") else { return nil }
            return shortRecords[DNSZoneBuilder.contextKey(
                stack: context.stack,
                network: context.network
            )]?[canonical]
        }
    }

    func ptrNames(for name: String) -> [String]? {
        ptrRecords[DNSZoneBuilder.canonicalName(name)]
    }

    func isAuthoritative(for name: String, horizon: DNSHorizon) -> Bool {
        let canonical = DNSZoneBuilder.canonicalName(name)
        if addresses(for: canonical, horizon: horizon) != nil
            || ptrRecords[canonical] != nil
            || canonical == "vz.test"
            || canonical.hasSuffix(".vz.test")
        {
            return true
        }
        guard DNSZoneBuilder.isIPv4Reverse(canonical) else { return false }
        switch horizon {
        case .host:
            // Loop guard: a stale `/etc/resolver/in-addr.arpa` may still route
            // the whole reverse tree here; forwarding via the system resolver
            // would recurse back into vz-edge (SERVFAIL loop).
            return true
        case .guest:
            return matchingReverseZone(for: canonical) != nil
        }
    }

    /// Longest reverse zone covering `name`, or nil when outside the
    /// hypernetwork reverse zones. Zones are octet-aligned
    /// (`a` / `b.a` / `c.b.a` + `.in-addr.arpa`, i.e. 3–5 labels).
    func matchingReverseZone(for name: String) -> String? {
        let labels = DNSZoneBuilder.canonicalName(name).split(separator: ".")
        guard labels.count >= 3 else { return nil }
        for take in stride(from: min(5, labels.count), through: 3, by: -1) {
            let candidate = labels.suffix(take).joined(separator: ".")
            if reverseZones.contains(candidate) { return candidate }
        }
        return nil
    }

    /// SOA owner for negative answers (enables negative caching, RFC 2308).
    func authorityZone(for name: String) -> String {
        let canonical = DNSZoneBuilder.canonicalName(name)
        if DNSZoneBuilder.isIPv4Reverse(canonical) {
            return matchingReverseZone(for: canonical) ?? "in-addr.arpa"
        }
        var best: String?
        for zone in zones where canonical == zone || canonical.hasSuffix(".\(zone)") {
            if zone.count > (best?.count ?? -1) { best = zone }
        }
        return best ?? "vz.test"
    }

    private func wildcardAddresses(for name: String) -> [String]? {
        wildcardRecords
            .filter { name != $0.key && name.hasSuffix(".\($0.key)") }
            .sorted { $0.key.count > $1.key.count }
            .first?.value
    }
}

struct DNSRuntimeRecord: Equatable, Sendable {
    let name: String
    let network: String
    let listenerNetwork: String
    let stack: String
    let project: String
    let ip: String
}

struct DNSGuestContext: Equatable, Sendable {
    let network: String
    let project: String?
    let stack: String?
    let gateway: String
    let hostService: String
}

enum DNSHorizon: Equatable, Sendable, CustomStringConvertible {
    case host
    case guest(DNSGuestContext)

    var description: String {
        switch self {
        case .host: return "host"
        case let .guest(context): return "guest:\(context.network)"
        }
    }
}

enum DNSZoneBuilder {
    static let serviceLabel = "vzctl.dev/dns-services"

    /// Host-owned ingress/OIDC names (without trailing dot), e.g. `auth.svc.edge-dmz.vz.test`.
    static func build(
        snapshot: NetworkSnapshot,
        ttl: UInt32,
        hostServices: [String] = [],
        ingressGuestAddresses: [String: [String: String]] = [:],
        runtimeRecords: [DNSRuntimeRecord] = []
    ) -> DNSZone {
        // A stable network ID may retain a legacy short name, or contain a project
        // prefix. Duplicate IDs are invalid input; never select an arbitrary owner.
        let networks = Dictionary(grouping: snapshot.networks, by: \.id)
            .compactMapValues { $0.count == 1 ? $0.first : nil }
        var records: [String: Set<String>] = [:]
        var wildcardRecords: [String: Set<String>] = [:]
        var shortRecords: [String: [String: Set<String>]] = [:]
        var ptrRecords: [String: Set<String>] = [:]
        var zones: Set<String> = []
        for attachment in snapshot.attachments {
            guard let network = networks[attachment.networkID],
                  attachment.networkName == network.name,
                  network.runtimeState == "active",
                  let cidr = try? IPv4CIDR(network.cidr), cidr.contains(attachment.ip),
                  let project = attachment.project ?? network.project,
                  let vm = dnsLabel(vmDNSLabel(attachment.vmID)),
                  let net = dnsLabel(network.name),
                  let stack = dnsLabel(project),
                  DNSWireCodec.ipv4Bytes(attachment.ip) != nil
            else {
                continue
            }

            let zone = "\(stack).vz.test"
            zones.insert(zone)
            let fqdn = "\(vm).\(net).\(zone)"
            insertMachineRecord(
                name: vm,
                fqdn: fqdn,
                ip: attachment.ip,
                listenerNetwork: network.id,
                stack: stack,
                records: &records,
                wildcardRecords: &wildcardRecords,
                shortRecords: &shortRecords,
                ptrRecords: &ptrRecords
            )

            let rawServices = attachment.labels[serviceLabel]
                ?? network.labels[serviceLabel]
                ?? ""
            for rawService in rawServices.split(separator: ",") {
                guard let service = dnsLabel(String(rawService).trimmingCharacters(in: .whitespaces))
                else {
                    continue
                }
                records["\(service).svc.\(zone)", default: []].insert(attachment.ip)
            }
        }

        for runtime in runtimeRecords {
            guard let name = dnsLabel(runtime.name), name != "svc",
                  let network = dnsLabel(runtime.network),
                  let stack = dnsLabel(runtime.stack),
                  DNSWireCodec.ipv4Bytes(runtime.ip) != nil
            else { continue }
            let zone = "\(stack).vz.test"
            let fqdn = "\(name).\(network).\(zone)"
            zones.insert(zone)
            insertMachineRecord(
                name: name,
                fqdn: fqdn,
                ip: runtime.ip,
                listenerNetwork: runtime.listenerNetwork,
                stack: stack,
                records: &records,
                wildcardRecords: &wildcardRecords,
                shortRecords: &shortRecords,
                ptrRecords: &ptrRecords
            )
        }

        var reverseZones: Set<String> = []
        for network in snapshot.networks where network.runtimeState == "active" {
            reverseZones.formUnion(self.reverseZones(forCIDR: network.cidr))
        }

        var hostRecords: [String: [String]] = [:]
        var ingressProjects: [String: String] = [:]
        for raw in hostServices {
            let name = canonicalName(raw)
            guard !name.isEmpty else { continue }
            // Resolve project for split-horizon gateway mapping.
            let parts = name.split(separator: ".")
            var project: String?
            // short.svc.project.vz.test → project at count-3
            if parts.count >= 4,
               parts[parts.count - 2] == "vz",
               parts[parts.count - 1] == "test",
               parts[parts.count - 3] != "svc"
            {
                project = String(parts[parts.count - 3])
            } else if parts.count >= 5,
                      parts[parts.count - 2] == "vz",
                      parts[parts.count - 1] == "test",
                      parts[parts.count - 4] == "svc"
            {
                project = String(parts[parts.count - 3])
            }

            // Split horizon: Mac `/etc/resolver` → loopback (host cannot dial its
            // own bridge alias: EHOSTDOWN). Guests → host-service `.253`
            // (PF admits only ingress ports there; never 127.0.0.1 — that would be the
            // guest's own loopback if mDNSResponder steals the query).
            hostRecords[name] = ["127.0.0.1"]
            if let project { ingressProjects[name] = project }
            zones.insert(zoneName(from: name))
        }

        return DNSZone(
            records: records.mapValues { $0.sorted() },
            wildcardRecords: wildcardRecords.mapValues { $0.sorted() },
            shortRecords: shortRecords.mapValues { names in
                names.mapValues { $0.sorted() }
            },
            ptrRecords: ptrRecords.mapValues { $0.sorted() },
            hostRecords: hostRecords,
            ingressGuestAddresses: ingressGuestAddresses,
            ingressProjects: ingressProjects,
            reverseZones: reverseZones,
            zones: zones.filter { !$0.isEmpty },
            ttl: min(30, max(5, ttl))
        )
    }

    /// Octet-aligned IPv4 reverse zones covering `cidr`, e.g. `10.0.80.0/24` →
    /// `80.0.10.in-addr.arpa`. Prefixes between octet boundaries expand into
    /// multiple zones (a /23 claims two /24 zones); prefixes longer than /24
    /// claim the enclosing /24 zone.
    static func reverseZones(forCIDR cidr: String) -> [String] {
        guard let parsed = try? IPv4CIDR(cidr) else { return [] }
        let octets = min(3, (parsed.prefixLength + 7) / 8)
        let zoneBits = octets * 8
        let count = parsed.prefixLength >= zoneBits
            ? 1
            : 1 << (zoneBits - parsed.prefixLength)
        let stride = UInt32(1) << UInt32(32 - zoneBits)
        return (0 ..< count).map { index in
            let base = parsed.network &+ UInt32(index) &* stride
            let name = (0 ..< octets)
                .map { String((base >> UInt32(24 - 8 * $0)) & 0xFF) }
                .reversed()
                .joined(separator: ".")
            return "\(name).in-addr.arpa"
        }
    }

    static func canonicalName(_ name: String) -> String {
        name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    static func contextKey(stack: String?, network: String) -> String {
        "\(stack ?? "")|\(canonicalName(network))"
    }

    private static func insertMachineRecord(
        name: String,
        fqdn: String,
        ip: String,
        listenerNetwork: String,
        stack: String,
        records: inout [String: Set<String>],
        wildcardRecords: inout [String: Set<String>],
        shortRecords: inout [String: [String: Set<String>]],
        ptrRecords: inout [String: Set<String>]
    ) {
        records[fqdn, default: []].insert(ip)
        wildcardRecords[fqdn, default: []].insert(ip)
        let key = contextKey(stack: stack, network: listenerNetwork)
        shortRecords[key, default: [:]][name, default: []].insert(ip)
        if let reverse = reverseName(for: ip) {
            ptrRecords[reverse, default: []].insert(fqdn)
        }
    }

    static func reverseName(for ip: String) -> String? {
        guard let bytes = DNSWireCodec.ipv4Bytes(ip) else { return nil }
        return bytes.reversed().map(String.init).joined(separator: ".") + ".in-addr.arpa"
    }

    /// Dotted-quad IPv4 used as a DNS name (`192.168.171.199`), not a hostname.
    static func ipv4Literal(_ name: String) -> String? {
        let canonical = canonicalName(name)
        let labels = canonical.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count == 4, DNSWireCodec.ipv4Bytes(canonical) != nil else { return nil }
        return canonical
    }

    /// IPv4 reverse tree. The host horizon answers the whole tree locally as a
    /// loop guard (a stale `/etc/resolver/in-addr.arpa` would bounce unknown
    /// PTRs back into vz-edge); the guest horizon only claims the hypernetwork
    /// reverse zones and forwards everything else upstream.
    static func isIPv4Reverse(_ name: String) -> Bool {
        let canonical = canonicalName(name)
        return canonical == "in-addr.arpa" || canonical.hasSuffix(".in-addr.arpa")
    }

    private static func zoneName(from host: String) -> String {
        let parts = host.split(separator: ".")
        guard parts.count >= 3 else { return host }
        return parts.suffix(3).joined(separator: ".")
    }

    private static func dnsLabel(_ value: String) -> String? {
        let label = value.lowercased()
        guard !label.isEmpty,
              label.utf8.count <= 63,
              label.first?.isLetter == true || label.first?.isNumber == true,
              label.last?.isLetter == true || label.last?.isNumber == true,
              label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" })
        else {
            return nil
        }
        return label
    }

    /// Runtime VM IDs may be namespaced as `{project}/{vm}`; DNS uses the basename.
    static func vmDNSLabel(_ value: String) -> String {
        if let slash = value.lastIndex(of: "/") {
            let basename = String(value[value.index(after: slash)...])
            return basename.isEmpty ? value : basename
        }
        return value
    }
}
