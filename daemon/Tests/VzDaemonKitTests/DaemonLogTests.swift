import Foundation
import Testing
@testable import VzDaemonKit

struct DaemonLogTests {
    @Test func linesStartWithAnUTCTimestamp() {
        let line = DaemonLog.line("helper neti/main: supervisor unavailable", at: Date(timeIntervalSince1970: 1_765_272_328.5))
        #expect(line == "2025-12-09T09:25:28.500Z helper neti/main: supervisor unavailable")
    }
}
