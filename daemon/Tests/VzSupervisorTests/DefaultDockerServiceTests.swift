import Foundation
import Testing
@testable import VzSupervisor

@Suite("Default Docker service")
struct DefaultDockerServiceTests {
    /// A service whose child runs `script`; `$LOG` collects its output.
    private func service(_ script: String, log: URL) -> DefaultDockerService {
        DefaultDockerService(restartDelay: 0.05) {
            .init(executable: "/bin/sh", arguments: ["-c", script], environment: ["LOG": log.path])
        }
    }

    private func withLog(_ body: (URL) throws -> Void) rethrows {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("vz-docker-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: log) }
        try body(log)
    }

    private func lines(_ log: URL) -> [Substring] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
    }

    private func waitForLines(_ count: Int, in log: URL) -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if lines(log).count >= count { return true }
            usleep(10_000)
        }
        return false
    }

    @Test func restartsAChildThatEnds() {
        withLog { log in
            let service = service("echo started >> \"$LOG\"", log: log)
            service.start()
            #expect(waitForLines(3, in: log))
            service.stop()
        }
    }

    @Test func stopClosesStdinAndKeepsTheChildDown() {
        withLog { log in
            let service = service("echo started >> \"$LOG\"; cat; echo ended >> \"$LOG\"", log: log)
            service.start()
            #expect(waitForLines(1, in: log))
            service.stop()
            #expect(lines(log) == ["started", "ended"])
            usleep(200_000)
            #expect(lines(log) == ["started", "ended"])
        }
    }
}
