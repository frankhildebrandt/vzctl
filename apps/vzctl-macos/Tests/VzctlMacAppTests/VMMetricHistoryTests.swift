import Foundation
import SupervisorKit
import Testing
@testable import VzctlMacApp

private func stats(cpu: String, memory: String, disk: String) throws -> VMStats {
    let json = "{\"cpu\":{\"percent\":" + cpu + "},\"memory\":" + memory + ",\"disk\":" + disk + "}"
    return try JSONDecoder().decode(VMStats.self, from: Data(json.utf8))
}

@Test func metricHistoryKeepsTheNewestSixtySamples() throws {
    var history = VMMetricHistory()
    for index in 0..<65 {
        history.append(try stats(cpu: String(index), memory: #"{"used_mib":512,"total_mib":1024}"#,
                                  disk: #"{"read_iops":1,"write_iops":2}"#))
    }
    #expect(history.cpu.count == VMMetricHistory.capacity)
    #expect(history.cpu.first == 5 && history.cpu.last == 64)
    #expect(history.ram.allSatisfy { $0 == 50 })
    #expect(history.iops.last == 3)
}

@Test func firstSampleWithoutDeltasShowsNoValue() throws {
    let first = try stats(cpu: "null", memory: #"{"used_mib":0,"total_mib":0}"#,
                          disk: #"{"read_iops":null,"write_iops":null}"#)
    #expect(VMMetricHistory.iops(first) == nil)
    #expect(VMMetricHistory.ramPercent(first) == nil)
    var history = VMMetricHistory()
    history.append(first)
    #expect(history.cpu == [0] && history.iops == [0])
}
