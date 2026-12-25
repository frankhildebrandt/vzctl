import Darwin
import Foundation
import VzDaemonKit

/// Watches `/Volumes` and asks `vzctl storage status` what a mount or eject
/// means for the VMs. The CLI owns placement and repairs the links of volumes
/// that came back; this publishes `storage.status.changed` and reports running
/// VMs whose disk is gone.
final class StorageMonitor: @unchecked Sendable {
    /// The `storage status` payload (envelope `summary`).
    typealias Worker = @Sendable () throws -> JSONValue
    typealias Event = @Sendable (String, [String: JSONValue]) -> Void
    /// Volume name by the ID of a running VM whose disk is gone.
    typealias DisksLost = @Sendable ([String: String]) -> Void
    /// Returns once the user let vzctl use the volume with this UUID or refused.
    typealias AwaitAnswer = @Sendable (String) -> Void

    private let queue = DispatchQueue(label: "vzctl.storage-monitor", qos: .utility)
    private let directory: String
    private let settle: TimeInterval
    private let worker: Worker
    private let isRunning: @Sendable (String) -> Bool
    private let event: Event
    private let disksLost: DisksLost
    private let awaitAnswer: AwaitAnswer
    private var source: DispatchSourceFileSystemObject?
    private var scheduled = false
    private var stopped = false
    private var awaitsAnswer = false
    private var lastPlacement: JSONValue?
    /// Seen missing once; a volume that is only being renamed is back by the next look.
    private var suspects: Set<String> = []

    init(directory: String = "/Volumes", settle: TimeInterval = 1.5, worker: @escaping Worker,
         isRunning: @escaping @Sendable (String) -> Bool, event: @escaping Event, disksLost: @escaping DisksLost,
         awaitAnswer: @escaping AwaitAnswer) {
        self.directory = directory
        self.settle = settle
        self.worker = worker
        self.isRunning = isRunning
        self.event = event
        self.disksLost = disksLost
        self.awaitAnswer = awaitAnswer
    }

    func start() {
        queue.async { [self] in
            guard source == nil, !stopped else { return }
            let descriptor = open(directory, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else {
                DaemonLog.error("storage: cannot watch \(directory): \(String(cString: strerror(errno)))")
                return
            }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: [.write, .link], queue: queue
            )
            source.setEventHandler { [weak self] in self?.schedule() }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            self.source = source
            schedule()
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            source?.cancel()
            source = nil
        }
    }

    /// Mounting touches the directory several times; one look afterwards is enough.
    private func schedule() {
        guard !scheduled, !stopped else { return }
        scheduled = true
        queue.asyncAfter(deadline: .now() + settle) { [weak self] in self?.check() }
    }

    private func check() {
        scheduled = false
        guard !stopped else { return }
        let status: JSONValue
        do { status = try worker() } catch {
            DaemonLog.error("storage: status failed: \(error)")
            return
        }
        let placement = Self.placement(status)
        if let lastPlacement, lastPlacement != placement {
            event("storage.status.changed", ["status": placement])
        }
        lastPlacement = placement

        let gone = Self.missingDisks(status).filter { isRunning($0.key) }
        let lost = gone.filter { suspects.contains($0.key) }
        suspects = Set(gone.keys).subtracting(lost.keys)
        if !lost.isEmpty { disksLost(lost) }
        if !suspects.isEmpty { schedule() }
        lookAgainAfterAnswer(for: Self.waitingVolumes(status))
    }

    /// Answering the permission dialog mounts nothing, so nothing else would
    /// tell that a volume became usable.
    private func lookAgainAfterAnswer(for volumes: [String]) {
        guard !volumes.isEmpty, !awaitsAnswer else { return }
        awaitsAnswer = true
        Thread.detachNewThread { [weak self, awaitAnswer] in
            volumes.forEach(awaitAnswer)
            guard let self else { return }
            queue.async {
                self.awaitsAnswer = false
                self.schedule()
            }
        }
    }

    private static func waitingVolumes(_ status: JSONValue) -> [String] {
        guard case let .object(fields) = status, case let .array(volumes)? = fields["volumes"] else { return [] }
        return volumes.compactMap { volume in
            guard case let .object(volume) = volume, volume["state"] == .string("waiting"),
                  case let .string(uuid)? = volume["uuid"] else { return nil }
            return uuid
        }
    }

    /// The part of the status worth an event; free space changes all the time.
    private static func placement(_ status: JSONValue) -> JSONValue {
        guard case var .object(fields) = status else { return status }
        if case let .array(volumes)? = fields["volumes"] {
            fields["volumes"] = .array(volumes.map { volume in
                guard case let .object(all) = volume else { return volume }
                return .object(all.filter { ["uuid", "name", "state", "usable"].contains($0.key) })
            })
        }
        return .object(fields)
    }

    /// Volume name by VM ID for every VM whose volume is not connected.
    static func missingDisks(_ status: JSONValue) -> [String: String] {
        guard case let .object(fields) = status, case let .array(stacks)? = fields["stacks"] else { return [:] }
        var missing: [String: String] = [:]
        for case let .object(stack) in stacks {
            guard case let .array(vms)? = stack["vms"] else { continue }
            for case let .object(vm) in vms {
                guard case let .string(id)? = vm["id"], case let .object(storage)? = vm["storage"],
                      storage["state"] == .string("missing"), case let .string(volume)? = storage["volume"]
                else { continue }
                missing[id] = volume
            }
        }
        return missing
    }
}

extension StorageMonitor {
    static func cliWorker(stateDirectory: URL) -> Worker {
        {
            let result = try JobProcessRunner.run(
                executable: RestJobRunner(stateDirectory: stateDirectory).resolveVzctl(),
                arguments: ["storage", "status", "--format", "json"],
                environment: RestJobRunner.jobEnvironment(stateDirectory: stateDirectory),
                timeout: 30
            )
            guard result.exitCode == 0,
                  case let .object(envelope) = try JSONDecoder().decode(JSONValue.self, from: Data(result.stdout.utf8)),
                  let summary = envelope["summary"]
            else { throw ReconcileRPCError.invalid("vzctl storage status failed: \(result.stderr)") }
            return summary
        }
    }
}

extension SupervisorServer {
    func isActive(vmID: String) -> Bool {
        stateLock.withLock { ["starting", "running"].contains(helpers[vmID]?.state) }
    }

    /// Ends VMs whose disk was unplugged: their open files stay dead even when
    /// the volume returns, so only a new start can use the disk again.
    func endVMs(withLostDisks lost: [String: String]) {
        for (vmID, volume) in lost.sorted(by: { $0.key < $1.key }) {
            let message = "volume \"\(volume)\" was disconnected while the VM was running"
            let ended = stateLock.withLock { () -> HelperRecord? in
                guard let record = helpers[vmID], ["starting", "running"].contains(record.state),
                      (try? stopRecordedHelper(record, force: true)) == true else { return nil }
                let failed = HelperRecord(vmID: vmID, state: "failed", pid: record.pid,
                                          bundle: record.bundle, lastError: message)
                helpers[vmID] = failed
                return failed
            }
            guard let ended else { continue }
            DaemonLog.error("\(vmID): \(message)")
            emit(type: "vm.state", data: [
                "vm_id": .string(vmID), "state": .string(ended.state), "pid": .number(Double(ended.pid)),
                "bundle": .string(ended.bundle), "last_error": .string(message),
            ])
        }
    }
}
