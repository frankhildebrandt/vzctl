import Testing
@testable import SupervisorKit

@Test func textAlternativesAndMinimumLevelFilterTheSameRows() {
    let lines = [
        GuestLogLine(text: "Heartbeat", level: "info"),
        GuestLogLine(text: "WAIT for copy & paste", level: "WARN"),
        GuestLogLine(text: "Gäste offline", level: "error"),
        GuestLogLine(text: "unrelated", level: "fatal"),
        GuestLogLine(text: "wait without level")
    ]
    var filter = GuestLogFilter()
    #expect(filter.apply(to: lines) == lines)
    filter.text = "  wait | GÄSTE  "
    #expect(filter.apply(to: lines) == [lines[1], lines[2], lines[4]])
    filter.minimumLevel = .warn
    #expect(filter.apply(to: lines) == [lines[1], lines[2]])
    filter.minimumLevel = .error
    #expect(filter.apply(to: lines) == [lines[2]])
    filter.text = ""
    #expect(filter.apply(to: lines) == [lines[2], lines[3]])
}
