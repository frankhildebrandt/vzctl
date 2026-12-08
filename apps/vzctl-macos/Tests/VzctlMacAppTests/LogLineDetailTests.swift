import AppKit
import SupervisorKit
import Testing
@testable import VzctlMacApp

@MainActor @Test func copyUsesTheExactSelectedTextOnAPrivatePasteboard() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let raw = "  Meldung\nzweite Zeile\t✓ "
    let line = GuestLogLine(text: raw, index: 42, level: "warn", fields: ["pid": "17"])
    let detail = LogLineDetail(line: line, source: "app", l: { de, _ in de })
    #expect(detail.copyText(to: board))
    #expect(board.string(forType: .string) == raw)
}
