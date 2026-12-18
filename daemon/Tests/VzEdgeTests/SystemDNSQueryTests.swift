import Foundation
import Testing

@testable import VzEdge

private let alias = SystemDNSRecord(
    name: "probe.example.", type: 5, dnsClass: 1, ttl: 300,
    rdata: Data([4] + Array("edge".utf8) + [7] + Array("example".utf8) + [0])
)

@Test func systemResolverWaitsForAddressesAfterAnIsolatedCNAMEBatch() {
    let query = SystemDNSQueryBox(questionType: 1)
    let first = SystemDNSRecord(
        name: "edge.example.", type: 1, dnsClass: 1, ttl: 30, rdata: Data([192, 0, 2, 1])
    )
    var second = first
    second.rdata = Data([192, 0, 2, 2])

    query.receive(alias, moreComing: false)
    query.receive(first, moreComing: true)
    query.receive(second, moreComing: false)

    #expect(query.wait(timeout: 0) == [alias, first, second])
}

@Test func systemResolverKeepsAnAliasUntilTheAAAAQueryEnds() {
    let query = SystemDNSQueryBox(questionType: 28)
    query.receive(alias, moreComing: false)
    #expect(query.wait(timeout: 0) == nil)

    // A negative DNS-SD result ends the lookup without an address.
    query.finish()
    #expect(query.wait(timeout: 0) == [alias])
}

@Test(arguments: [UInt16(5), 255])
func systemResolverAcceptsAnAliasForCNAMEAndANY(_ questionType: UInt16) {
    let query = SystemDNSQueryBox(questionType: questionType)
    query.receive(alias, moreComing: false)
    #expect(query.wait(timeout: 0) == [alias])
}
