import Darwin
import Foundation

struct DNSQuestion {
    let name: String
    let type: UInt16
    let dnsClass: UInt16
    let endOffset: Int
}

/// DNS wire format (RFC 1035): question parsing, authoritative A/PTR/SOA
/// answers and error responses. Pure functions over `Data`, no socket I/O.
enum DNSWireCodec {
    static let dnsHeaderLength = 12

    static func dnsProbeQuery() -> Data {
        var packet = Data([0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        for label in "vz.test".split(separator: ".") {
            packet.append(UInt8(label.utf8.count))
            packet.append(contentsOf: label.utf8)
        }
        packet.append(0)
        packet.append(contentsOf: [0, 1, 0, 1])
        return packet
    }

    static func ipv4Bytes(_ value: String) -> [UInt8]? {
        var address = in_addr()
        guard inet_pton(AF_INET, value, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address.s_addr) { Array($0) }
    }

    static func parseQuestion(_ message: Data) -> DNSQuestion? {
        guard message.count >= dnsHeaderLength,
              readUInt16(message, 4) == 1
        else {
            return nil
        }
        var offset = dnsHeaderLength
        guard let name = decodeName(message, offset: &offset),
              offset + 4 <= message.count,
              let type = readUInt16(message, offset),
              let dnsClass = readUInt16(message, offset + 2)
        else {
            return nil
        }
        return DNSQuestion(
            name: DNSZoneBuilder.canonicalName(name),
            type: type,
            dnsClass: dnsClass,
            endOffset: offset + 4
        )
    }

    private static func decodeName(_ message: Data, offset: inout Int) -> String? {
        var labels: [String] = []
        var cursor = offset
        var jumped = false
        var visited: Set<Int> = []

        while cursor < message.count {
            guard !visited.contains(cursor) else { return nil }
            visited.insert(cursor)
            let length = Int(message[cursor])
            if length == 0 {
                cursor += 1
                if !jumped { offset = cursor }
                return labels.joined(separator: ".")
            }
            if length & 0xC0 == 0xC0 {
                guard cursor + 1 < message.count else { return nil }
                let pointer = ((length & 0x3F) << 8) | Int(message[cursor + 1])
                guard pointer < message.count else { return nil }
                if !jumped { offset = cursor + 2 }
                jumped = true
                cursor = pointer
                continue
            }
            guard length <= 63, cursor + 1 + length <= message.count else { return nil }
            let bytes = message[(cursor + 1)..<(cursor + 1 + length)]
            guard let label = String(bytes: bytes, encoding: .utf8) else { return nil }
            labels.append(label)
            cursor += 1 + length
            if !jumped { offset = cursor }
        }
        return nil
    }

    static func authoritativeResponse(
        _ request: Data,
        question: DNSQuestion,
        addresses: [String],
        ttl: UInt32,
        responseCode: UInt16 = 0,
        authorityZone: String? = nil
    ) -> Data {
        let soa = authorityZone.flatMap { soaRecord(zone: $0, ttl: ttl) }
        var response = Data()
        appendUInt16(readUInt16(request, 0) ?? 0, to: &response)
        let requestFlags = readUInt16(request, 2) ?? 0
        appendUInt16(0x8480 | (requestFlags & 0x0100) | responseCode, to: &response)
        appendUInt16(1, to: &response)
        appendUInt16(UInt16(addresses.count), to: &response)
        appendUInt16(soa == nil ? 0 : 1, to: &response)
        appendUInt16(0, to: &response)
        response.append(request[dnsHeaderLength..<question.endOffset])

        for address in addresses {
            guard let bytes = ipv4Bytes(address) else { continue }
            appendUInt16(0xC00C, to: &response)
            appendUInt16(1, to: &response)
            appendUInt16(1, to: &response)
            appendUInt32(ttl, to: &response)
            appendUInt16(4, to: &response)
            response.append(contentsOf: bytes)
        }
        if let soa {
            response.append(soa)
        }
        return response
    }

    /// Synthetic SOA for negative answers so clients can cache NXDOMAIN/NODATA
    /// (RFC 2308). MNAME/RNAME are informational; minimum doubles as negative TTL.
    private static func soaRecord(zone: String, ttl: UInt32) -> Data? {
        guard let owner = encodeDNSName(zone),
              let primary = encodeDNSName("dns.vz.test"),
              let contact = encodeDNSName("hostmaster.vz.test")
        else {
            return nil
        }
        var rdata = Data()
        rdata.append(primary)
        rdata.append(contact)
        appendUInt32(1, to: &rdata)
        appendUInt32(ttl, to: &rdata)
        appendUInt32(ttl, to: &rdata)
        appendUInt32(86_400, to: &rdata)
        appendUInt32(ttl, to: &rdata)

        var record = Data()
        record.append(owner)
        appendUInt16(6, to: &record)
        appendUInt16(1, to: &record)
        appendUInt32(ttl, to: &record)
        appendUInt16(UInt16(rdata.count), to: &record)
        record.append(rdata)
        return record
    }

    static func authoritativePTRResponse(
        _ request: Data,
        question: DNSQuestion,
        names: [String],
        ttl: UInt32
    ) -> Data {
        var response = Data()
        appendUInt16(readUInt16(request, 0) ?? 0, to: &response)
        let requestFlags = readUInt16(request, 2) ?? 0
        appendUInt16(0x8480 | (requestFlags & 0x0100), to: &response)
        appendUInt16(1, to: &response)
        appendUInt16(UInt16(names.count), to: &response)
        appendUInt16(0, to: &response)
        appendUInt16(0, to: &response)
        response.append(request[dnsHeaderLength..<question.endOffset])

        for name in names {
            guard let encoded = encodeDNSName(name) else { continue }
            appendUInt16(0xC00C, to: &response)
            appendUInt16(12, to: &response)
            appendUInt16(1, to: &response)
            appendUInt32(ttl, to: &response)
            appendUInt16(UInt16(encoded.count), to: &response)
            response.append(encoded)
        }
        return response
    }

    private static func encodeDNSName(_ name: String) -> Data? {
        var encoded = Data()
        for label in DNSZoneBuilder.canonicalName(name).split(separator: ".") {
            guard !label.isEmpty, label.utf8.count <= 63 else { return nil }
            encoded.append(UInt8(label.utf8.count))
            encoded.append(contentsOf: label.utf8)
        }
        encoded.append(0)
        return encoded
    }

    static func errorResponse(_ request: Data, responseCode: UInt16) -> Data {
        guard request.count >= dnsHeaderLength else { return Data() }
        var response = Data()
        appendUInt16(readUInt16(request, 0) ?? 0, to: &response)
        let requestFlags = readUInt16(request, 2) ?? 0
        appendUInt16(0x8080 | (requestFlags & 0x0100) | responseCode, to: &response)
        appendUInt16(0, to: &response)
        appendUInt16(0, to: &response)
        appendUInt16(0, to: &response)
        appendUInt16(0, to: &response)
        return response
    }

    static func readUInt16(_ data: Data, _ offset: Int) -> UInt16? {
        guard offset + 2 <= data.count else { return nil }
        return UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}
