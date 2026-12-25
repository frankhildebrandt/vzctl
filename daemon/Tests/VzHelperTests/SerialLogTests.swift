import Foundation
import Testing
@testable import VzHelper

struct SerialLogTests {
    @Test func restartKeepsTheLogOfThePreviousRun() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("web.serial.log")
        for run in ["first", "crash", "current"] {
            try SerialLog.open(at: log).write(contentsOf: Data(run.utf8))
        }
        #expect(try String(contentsOf: log, encoding: .utf8) == "current")
        let previous = log.appendingPathExtension("previous")
        #expect(try String(contentsOf: previous, encoding: .utf8) == "crash")
        let mode = try FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }
}
