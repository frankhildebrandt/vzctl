import Foundation
import SupervisorKit
import Testing
@testable import VzctlMacApp

@Test func serviceInventoryCombinesStateAndTextWithoutChangingTotals() throws {
    let rows = Data("""
    [
      {"name":"one-shot.service","active":"active","sub":"exited","description":"Cache warmup"},
      {"name":"watch.socket","active":"active","sub":"listening"},
      {"name":"backup.timer","active":"active","sub":"waiting","description":"Backup schedule"},
      {"name":"stopped.service","active":"inactive","sub":"dead"},
      {"name":"broken.service","active":"failed","sub":"failed"},
      {"name":"cache.service","active":"ACTIVE","sub":"RUNNING","description":"Cache server"}
    ]
    """.utf8)
    let inventory = VMUnitInventory(try JSONDecoder().decode([VMUnit].self, from: rows))

    #expect(inventory.count(.all) == 6)
    #expect(inventory.count(.running) == 3)
    #expect(inventory.count(.inactive) == 3)
    #expect(inventory.matching(.all, query: " ").map(\.name) ==
            ["backup.timer", "cache.service", "watch.socket", "broken.service", "one-shot.service", "stopped.service"])
    #expect(inventory.matching(.all, query: " cAcHe ").map(\.name) == ["cache.service", "one-shot.service"])
    #expect(inventory.matching(.running, query: "cache").map(\.name) == ["cache.service"])
    #expect(inventory.matching(.inactive, query: "CaChe").map(\.name) == ["one-shot.service"])
    #expect(inventory.matching(.inactive, query: "schedule").isEmpty)
    #expect(VMUnitInventory().count(.inactive) == 0)
}
