import Foundation
import VzDaemonKit

struct DNSConfiguration: Sendable {
    let hostAddress: String
    let hostPort: UInt16
    /// Public port configured as nameserver in Guests.
    let guestPort: UInt16
    /// Exclusive socket port behind the PF redirect for privileged Guest DNS.
    let guestBackendPort: UInt16
    let ttl: UInt32
    let upstream: String

    init(
        hostAddress: String,
        hostPort: UInt16,
        guestPort: UInt16,
        guestBackendPort: UInt16? = nil,
        ttl: UInt32,
        upstream: String
    ) {
        self.hostAddress = hostAddress
        self.hostPort = hostPort
        self.guestPort = guestPort
        self.guestBackendPort = guestBackendPort
            ?? (DnsBind.needsPrivilege(port: guestPort)
                ? DnsBind.defaultGuestDNSBackendPort : guestPort)
        self.ttl = ttl
        self.upstream = upstream
    }

    static func environment(
        _ values: [String: String] = ProcessInfo.processInfo.environment
    ) -> DNSConfiguration {
        let guestPort = port(values["VZCTL_DNS_GUEST_PORT"])
            ?? DnsBind.defaultGuestDNSPort
        return DNSConfiguration(
            hostAddress: values["VZCTL_DNS_HOST"] ?? "127.0.0.1",
            hostPort: port(values["VZCTL_DNS_PORT"]) ?? 15_353,
            guestPort: guestPort,
            guestBackendPort: port(values["VZCTL_DNS_GUEST_BACKEND_PORT"]),
            ttl: UInt32(values["VZCTL_DNS_TTL"] ?? "") ?? 15,
            upstream: values["VZCTL_DNS_UPSTREAM"] ?? "system"
        )
    }

    private static func port(_ value: String?) -> UInt16? {
        guard let parsed = value.flatMap(UInt16.init), parsed > 0 else { return nil }
        return parsed
    }
}

struct DNSHealth: Sendable {
    let ok: Bool
    let listeners: [String]
    let records: Int
    let zones: Int
    let ttl: UInt32
    let upstream: String
    let lastError: String?

    var json: JSONValue {
        .object([
            "ok": .bool(ok),
            "listeners": .array(listeners.map(JSONValue.string)),
            "records": .number(Double(records)),
            "zones": .number(Double(zones)),
            "ttl": .number(Double(ttl)),
            "upstream": .string(upstream),
            "last_error": lastError.map(JSONValue.string) ?? .null,
        ])
    }
}
