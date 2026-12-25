import Foundation
import Testing
import VzDaemonKit
@testable import VzSupervisor

struct StorageTests {
    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vzstorage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func awaitCondition(_ condition: () -> Bool) {
        let until = Date().addingTimeInterval(5)
        while !condition() && Date() < until { Thread.sleep(forTimeInterval: 0.005) }
        #expect(condition())
    }

    // MARK: Bundle disks

    /// `shop/db` with `disk.raw` on the volume "Work", mounted below `root`.
    private func linkedBundle(in root: URL) throws -> (disks: BundleDisks, file: URL) {
        let files = FileManager.default
        let home = root.appendingPathComponent("Volumes/Work/vzctl/AB-CD")
        let bundle = root.appendingPathComponent("vms/shop/db")
        let volumes = root.appendingPathComponent("volumes")
        for directory in [home, bundle, volumes] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try files.createSymbolicLink(at: volumes.appendingPathComponent("AB-CD"), withDestinationURL: home)
        let linked = volumes.appendingPathComponent("AB-CD/db.raw")
        try files.createSymbolicLink(atPath: bundle.appendingPathComponent("disk.raw").path, withDestinationPath: linked.path)
        try files.createSymbolicLink(atPath: bundle.appendingPathComponent("own.raw").path, withDestinationPath: "/nowhere")
        return (BundleDisks(bundle: bundle, stateDirectory: root), home.appendingPathComponent("db.raw"))
    }

    @Test func aMissingDiskNamesItsVolume() throws {
        try withDirectory { root in
            let (disks, file) = try linkedBundle(in: root)
            #expect(disks.externalFiles.map(\.lastPathComponent) == ["db.raw"])
            let error = #expect(throws: RestRouteError.self) { try disks.requireUsable(vmID: "shop/db") }
            #expect(error?.message == "volume \"Work\" is not connected; connect it to use shop/db")
            try Data().write(to: file)
            try disks.requireUsable(vmID: "shop/db")
        }
    }

    /// A FIFO holds `open` back until a writer comes, like macOS until the answer.
    @Test func aVolumeThatWaitsForPermissionAsksForIt() throws {
        try withDirectory { root in
            let (disks, file) = try linkedBundle(in: root)
            #expect(mkfifo(file.path, 0o600) == 0)
            let error = #expect(throws: RestRouteError.self) {
                try disks.requireUsable(vmID: "shop/db", answerTimeout: 0.05)
            }
            #expect(error?.message.contains("volume \"Work\" does not answer; allow access") == true)
            let writer = open(file.path, O_WRONLY)
            #expect(writer >= 0)
            close(writer)

            try FileManager.default.removeItem(at: file)
            try Data().write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            let refused = #expect(throws: RestRouteError.self) { try disks.requireUsable(vmID: "shop/db") }
            #expect(refused?.message.contains("is blocked by macOS") == true)
        }
    }

    @Test func vmStartIsRefusedWithoutTheVolume() throws {
        try withDirectory { root in
            _ = try linkedBundle(in: root)
            let bundle = root.appendingPathComponent("vms/shop/db")
            try Data(#"{"vm_id":"shop/db"}"#.utf8).write(to: bundle.appendingPathComponent("vm.json"))
            let server = try SupervisorServer(stateDirectory: root)
            let response = server.dispatchRPC(method: "vm.start", params: .object([
                "vm_id": .string("shop/db"), "bundle": .string(bundle.path),
            ]))
            #expect(response.error?.message.contains("volume \"Work\" is not connected") == true)
        }
    }

    // MARK: Monitor

    private final class Fake: @unchecked Sendable {
        private let lock = NSLock()
        /// One per status call; the last one repeats.
        private var states = ["available"]
        private var recorded: [JSONValue] = []
        private var gone: [[String: String]] = []
        private var asked: [String] = []

        var events: [JSONValue] { lock.withLock { recorded } }
        var lost: [[String: String]] { lock.withLock { gone } }
        var askedFor: [String] { lock.withLock { asked } }
        func set(_ states: String...) { lock.withLock { self.states = states } }

        func status() -> JSONValue {
            let state = lock.withLock { states.count > 1 ? states.removeFirst() : states[0] }
            let vms = ["shop/db", "shop/off"].map { id in
                JSONValue.object(["id": .string(id), "storage": .object([
                    "location": .string("AB-CD"), "volume": .string("Work"), "state": .string(state),
                ])])
            }
            return .object([
                "stacks": .array([.object(["name": .string("shop"), "vms": .array(vms)])]),
                "volumes": .array([.object(["uuid": .string("AB-CD"), "state": .string(state),
                                            "free_bytes": .number(Double.random(in: 0...1e9).rounded())])]),
            ])
        }

        /// The user allows access to the volume the monitor asked for.
        private func answer(for volume: String) {
            lock.withLock {
                asked.append(volume)
                states = ["available"]
            }
        }

        func monitor(watching directory: URL) -> StorageMonitor {
            StorageMonitor(directory: directory.path, settle: 0.05, worker: { self.status() },
                           isRunning: { $0 == "shop/db" },
                           event: { _, data in self.lock.withLock { self.recorded.append(.object(data)) } },
                           disksLost: { lost in self.lock.withLock { self.gone.append(lost) } },
                           awaitAnswer: { self.answer(for: $0) })
        }
    }

    private func mount(_ name: String, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: true)
    }

    @Test func anEjectIsPublishedAndOnlyRunningVMsLoseTheirDisk() throws {
        try withDirectory { root in
            let fake = Fake()
            let monitor = fake.monitor(watching: root)
            monitor.start()
            Thread.sleep(forTimeInterval: 0.2)
            // Something else mounts: free space differs, placement does not.
            try mount("Other", in: root)
            Thread.sleep(forTimeInterval: 0.2)
            #expect(fake.events.isEmpty)

            fake.set("missing")
            try mount("Trigger", in: root)
            awaitCondition { !fake.lost.isEmpty }
            #expect(fake.lost.first == ["shop/db": "Work"])
            #expect(fake.events.count == 1)
            monitor.stop()
        }
    }

    @Test func aVolumeThatReturnsAtOnceLosesNothing() throws {
        try withDirectory { root in
            let fake = Fake()
            fake.set("missing", "available")
            let monitor = fake.monitor(watching: root)
            monitor.start()
            // The second look sees the volume again and publishes the change.
            awaitCondition { fake.events.count == 1 }
            #expect(fake.lost.isEmpty)
            monitor.stop()
        }
    }

    @Test func anAnsweredDialogIsPublishedWithoutAMount() throws {
        try withDirectory { root in
            let fake = Fake()
            fake.set("waiting")
            let monitor = fake.monitor(watching: root)
            monitor.start()
            awaitCondition { fake.events.count == 1 }
            #expect(fake.askedFor == ["AB-CD"])
            #expect(fake.lost.isEmpty)
            monitor.stop()
        }
    }

    // MARK: REST

    @Test func routesRunTheCLI() throws {
        try withDirectory { root in
            let cli = root.appendingPathComponent("vzctl")
            try "#!/bin/sh\necho \"$*\" >> \"$(dirname \"$0\")/argv\"\necho '{\"status\":\"ok\",\"summary\":{}}'\n"
                .write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            let router = RestRouter(
                jobs: RestJobRunner(stateDirectory: root, vzctlPath: cli.path),
                database: try StateDatabase(path: root.appendingPathComponent("state.sqlite").path), stateDirectory: root
            )
            func call(_ method: String, _ path: String, _ body: String = "") -> Int {
                router.handle(RestHTTPRequest(method: method, path: path, query: [:], headers: [:], body: Data(body.utf8))).status
            }
            func lines() -> [String] {
                ((try? String(contentsOf: root.appendingPathComponent("argv"), encoding: .utf8)) ?? "")
                    .split(separator: "\n").map(String.init)
            }
            func idle() -> Bool { router.jobs.activeStackJob(projectID: "storage", path: "storage") == .null }

            #expect(call("GET", "/v1/storage") == 200)
            #expect(call("POST", "/v1/storage/default", #"{"volume":"Work","migrate":true}"#) == 202)
            awaitCondition { lines().count == 2 && idle() }
            #expect(call("POST", "/v1/storage/stacks/shop", #"{"volume":"default"}"#) == 202)
            awaitCondition { lines().count == 3 && idle() }
            #expect(lines() == ["storage status --format json", "storage default Work --migrate --format json",
                                "storage move shop --to default --format json"])

            #expect(call("POST", "/v1/storage/default") == 400)
            #expect(call("POST", "/v1/storage/default", #"{"volume":"--migrate"}"#) == 400)
            #expect(call("DELETE", "/v1/storage") == 405)
            #expect(call("GET", "/v1/storage/nope") == 404)
        }
    }
}
