import Darwin
import Foundation
import Testing
import VzDaemonKit
@testable import VzSupervisor

struct RestLogStreamTests {
    @Test func tailKeepsDeliveringAfterTheLogWasTrimmed() throws {
        let runner = makeRunner()
        let jobID = try runner.start(kind: "image.pull", arguments: ["-c", "for i in $(seq 1 1200); do echo line-$i >&2; done"])
        try waitUntil { runner.get(jobID)?.status == .succeeded }
        let first = try #require(runner.logTail(jobID, from: 0))
        #expect(first.next >= 1200)
        #expect(first.lines.contains("line-1200"))
        #expect(runner.logTail(jobID, from: first.next - 1)?.lines.count == 1)
        #expect(runner.logTail(jobID, from: first.next)?.lines == [])
        #expect(runner.logTail("gone", from: 0) == nil)
    }

    @Test func quietGuestStreamEndsWhenTheClientLeaves() throws {
        let path = "/tmp/vzq-\(UUID().uuidString.prefix(8)).sock"
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        defer {
            Darwin.close(listener)
            Darwin.unlink(path)
        }
        #expect(SocketIO.withUnixAddress(path: path) { Darwin.bind(listener, $0, $1) } == 0)
        #expect(Darwin.listen(listener, 1) == 0)
        var client: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &client) == 0)
        defer { client.forEach { Darwin.close($0) } }
        let finished = DispatchSemaphore(value: 0)
        let served = client[1]
        Thread.detachNewThread {
            RestRouter.copyUnixSocket(path: path, to: served)
            finished.signal()
        }
        let helper = Darwin.accept(listener, nil, nil)
        defer { Darwin.close(helper) }
        #expect(SocketIO.writeAll(Data("line".utf8), to: helper))
        var buffer = [UInt8](repeating: 0, count: 4)
        #expect(Darwin.read(client[0], &buffer, 4) == 4)
        Darwin.shutdown(client[0], SHUT_RDWR)
        #expect(finished.wait(timeout: .now() + 5) == .success)
    }

    private func makeRunner() -> RestJobRunner {
        RestJobRunner(stateDirectory: FileManager.default.temporaryDirectory, vzctlPath: "/bin/sh")
    }

    private func waitUntil(_ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            try #require(Date() < deadline)
            Thread.sleep(forTimeInterval: 0.02)
        }
    }
}
