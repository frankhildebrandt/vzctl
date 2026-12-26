import Foundation
import Testing
import VzDaemonKit
@testable import VzSupervisor

struct RestJobExecutionTests {
    @Test func largeInputAndBothOutputPipesMakeProgressTogether() throws {
        let payload = String(repeating: "abcdefghijk\n", count: 50_000)
        // Bound the fixture itself in case the runner ever blocks before its deadline again.
        let result = try JobProcessRunner.run(
            executable: "/usr/bin/perl",
            arguments: ["-e", #"alarm 8; print "\0" x 200000; print STDERR "\0" x 300000; print while <STDIN>"#],
            environment: [:], timeout: 5, stderrLimit: 256, stdin: Data(payload.utf8)
        )
        #expect(result.exitCode == 0)
        #expect(result.stdout.utf8.count == 200_000 + payload.utf8.count)
        #expect(result.stdout.hasSuffix(payload))
        #expect(result.stderr == "[earlier stderr truncated]\n" + String(repeating: "\0", count: 256))
    }

    @Test func earlyInputClosePreservesWorkerResponse() throws {
        let result = try makeRunner().runSync(
            arguments: ["-c", "exec 0<&-; printf rejected >&2; /bin/sleep 0.1; exit 7"],
            stdin: Data(repeating: 65, count: 1_048_576)
        )
        #expect(result.exitCode == 7)
        #expect(result.stderr == "rejected")
    }

    @Test func timeoutAppliesWhileWorkerDoesNotReadInput() throws {
        let start = ContinuousClock.now
        do {
            _ = try makeRunner(syncTimeout: 0.2).runSync(
                arguments: ["-c", "exec /bin/sleep 5"], stdin: Data(repeating: 65, count: 1_048_576)
            )
            Issue.record("a full stdin pipe must not bypass the job timeout")
        } catch JobProcessError.timedOut {}
        #expect(start.duration(to: .now) < .seconds(4))
    }

    @Test func syncDrainsBothPipesPastCapacity() throws {
        let runner = makeRunner()
        let result = try runner.runSync(arguments: [
            "-c", "/usr/bin/head -c 200000 /dev/zero & /usr/bin/head -c 200000 /dev/zero >&2; wait",
        ])
        #expect(result.exitCode == 0)
        #expect(result.stdout.utf8.count == 200_000)
        #expect(result.stderr.utf8.count == 200_000)
    }

    @Test func streamingDrainsLargeStdoutAndCapsUnterminatedStderrLine() throws {
        let runner = makeRunner()
        let id = try runner.start(kind: "test", arguments: [
            "-c", "/usr/bin/head -c 200000 /dev/zero; /usr/bin/head -c 800000 /dev/zero >&2",
        ])
        let job = try completed(runner, id)
        #expect(job.status == .succeeded)
        #expect(job.log.count == 1)
        #expect(job.log.first?.utf8.count == RestJobRunner.maxLineBytes)
        #expect(job.log.first?.hasSuffix("[line truncated]") == true)
        guard case let .object(result)? = job.result, case let .string(stdout)? = result["stdout"] else {
            Issue.record("expected captured stdout")
            return
        }
        #expect(stdout.utf8.count == 200_000)
    }

    @Test func outputLimitAndTimeoutAreExplicitFailures() throws {
        let runner = makeRunner(syncTimeout: 0.2)
        #expect(throws: JobProcessError.self) {
            _ = try runner.runSync(arguments: ["-c", "exec /bin/sleep 30"])
        }
        let normalRunner = makeRunner()
        do {
            _ = try normalRunner.runSync(arguments: ["-c", "/usr/bin/head -c 2000000 /dev/zero"])
            Issue.record("oversized stdout must not become a successful truncated response")
        } catch {
            #expect(String(describing: error).contains("output limit"))
        }
    }

    @Test func stderrRetainsBoundedTailAndSplitUTF8IsPreserved() throws {
        let runner = makeRunner()
        let result = try runner.runSync(arguments: [
            "-c", "/usr/bin/head -c 800000 /dev/zero >&2; printf 'last-error' >&2",
        ])
        #expect(result.stderr.hasPrefix("[earlier stderr truncated]"))
        #expect(result.stderr.hasSuffix("last-error"))
        #expect(result.stderr.utf8.count < 263_000)
        let box = StringBox()
        let accumulator = LineAccumulator { box.append($0) }
        let bytes = Array("größer\n".utf8)
        for byte in bytes { accumulator.append(Data([byte])) }
        accumulator.flush()
        #expect(box.snapshot() == ["größer"])
    }

    @Test func retainedJobsEvictCompletedButNeverActiveJobs() throws {
        let runner = makeRunner(retainedJobs: 2, activeJobs: 2)
        let active = try runner.start(kind: "active", arguments: ["-c", "exec /bin/sleep 30"])
        defer { runner.cancel(active) }
        let old = try runner.start(kind: "old", arguments: ["-c", "printf done"])
        _ = try completed(runner, old)
        let newest = try runner.start(kind: "new", arguments: ["-c", "printf done"])
        _ = try completed(runner, newest)
        #expect(runner.get(old) == nil)
        #expect(runner.get(active) != nil)
        #expect(runner.get(newest) != nil)
        #expect(runner.cancel(active))
        #expect(try completed(runner, active).status == .failed)
    }

    @Test func admissionIs429AndCancellationIsExplicitViaREST() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = makeRunner(activeJobs: 1)
        let id = try runner.start(kind: "active", arguments: ["-c", "exec /bin/sleep 30"])
        defer { runner.cancel(id) }
        do {
            _ = try runner.start(kind: "extra", arguments: ["-c", "printf never"])
            Issue.record("admission must reject excess active work")
        } catch let error as RestRouteError {
            #expect(error.status == 429)
        }
        let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
        let router = RestRouter(jobs: runner, database: database, stateDirectory: root)
        let request = RestHTTPRequest(
            method: "POST", path: "/v1/jobs/\(id)/cancel", query: [:], headers: [:], body: Data()
        )
        #expect(router.handle(request).status == 202)
        let job = try completed(runner, id)
        #expect(job.status == .failed)
        #expect(job.error?.contains("job cancelled") == true)
        #expect(router.handle(request).status == 409)
    }
}

@Test func recentJobsIncludeCompletedUpdatesWithoutPublishingOutputOrMixingStackPaths() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try StateDatabase(path: root.appendingPathComponent("state.sqlite").path)
    let runner = RestJobRunner(stateDirectory: root, vzctlPath: "/bin/sh")
    let router = RestRouter(jobs: runner, database: database, stateDirectory: root)
    let stack = try database.upsertStack(.init(id: "group/one", path: root.path, name: "one", openedAt: ""))
    let scope = RestStackJobScope(stack: stack, operation: "sources.update")
    let update = try runner.start(kind: "stack.sources.update",
                                  arguments: ["-c", "echo private >&2; exit 24"], stack: scope)
    let image = try runner.start(kind: "image.pull", arguments: ["-c", "echo private"])
    defer { runner.shutdown() }
    #expect(try completed(runner, update).error == "private\n")
    #expect(try completed(runner, image).status == .succeeded)
    func rows(_ path: String) throws -> [[String: String]] {
        let response = router.handle(.init(method: "GET", path: path, query: [:], headers: [:], body: Data()))
        try #require(response.status == 200)
        #expect(!String(decoding: response.body, as: UTF8.self).contains("private"))
        let list = try JSONDecoder().decode([String: [[String: String]]].self, from: response.body)
        return try #require(list["jobs"])
    }
    #expect(try rows("/v1/jobs").compactMap { $0["jobId"] } == [image, update])
    let path = "/v1/stacks/group%2Fone/jobs"
    let recent = try rows(path)
    #expect(recent.count == 1)
    let job = try #require(recent.first)
    #expect(job["jobId"] == update && job["status"] == "failed")
    #expect(job["projectId"] == stack.id && job["operation"] == "sources.update")
    #expect(job["registrationId"] == stack.registrationID)
    #expect(runner.get(update)?.json.objectFields?["registrationId"]?.stringValue == stack.registrationID)
    #expect(job["updatedAt"] != nil && job["createdAt"] != nil)
    #expect(job["log"] == nil && job["error"] == nil && job["result"] == nil && job["projectPath"] == nil)
    try database.upsertStack(.init(id: stack.id, path: "/another/path", name: stack.name, openedAt: ""))
    #expect(try rows(path).isEmpty)
    try database.upsertStack(stack)
    #expect(try rows(path).isEmpty)
    #expect(try rows("/v1/jobs").compactMap { $0["jobId"] } == [image, update])
}

private func makeRunner(
    retainedJobs: Int = 32, activeJobs: Int = 4, syncTimeout: TimeInterval = 5
) -> RestJobRunner {
    RestJobRunner(
        stateDirectory: FileManager.default.temporaryDirectory, vzctlPath: "/bin/sh",
        limits: .init(retainedJobs: retainedJobs, activeJobs: activeJobs, syncTimeout: syncTimeout, jobTimeout: 5)
    )
}

private func completed(_ runner: RestJobRunner, _ id: String) throws -> RestJob {
    let deadline = Date().addingTimeInterval(8)
    while Date() < deadline {
        if let job = runner.get(id), job.status == .failed || job.status == .succeeded { return job }
        Thread.sleep(forTimeInterval: 0.01)
    }
    runner.cancel(id)
    throw NSError(domain: "JobTestTimeout", code: 1)
}
