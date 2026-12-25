import Foundation
import SupervisorKit
import Testing

@Test(arguments: [
    ("\u{1b}[!p\u{1b}]104\u{07}\u{1b}[?7h\u{1b}[6n\u{1b}[32766;32766H\r\r", ""),
    ("\u{1b}[1;31mERROR\u{1b}[0m Port belegt", "ERROR Port belegt"),
    ("\u{1b}]0;Titel\u{1b}\\login: \u{1b}(B", "login: "),
    ("a\tb\nZeile ✓ [0m]", "a\tb\nZeile ✓ [0m]"),
])
func terminalCodesAreRemovedAndTextStays(raw: String, expected: String) {
    #expect(raw.withoutTerminalCodes == expected)
}

@Test func guestLogLinesArriveWithoutTerminalCodes() throws {
    let line = try JSONDecoder().decode(GuestLogLine.self, from: Data(#"{"text":"\u001b[32mINFO\u001b[0m bereit","index":3}"#.utf8))
    #expect(line.text == "INFO bereit")
}
