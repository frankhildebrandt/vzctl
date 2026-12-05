import Darwin
import Foundation
import VzDaemonKit

/// Runs `vzctl docker default maintain` periodically, one run at a time, and
/// publishes `docker.default.status.changed` when the outcome changes. The CLI
/// owns every decision (prune due, idle, skip when stopped); this only paces it.
final class DefaultDockerController: @unchecked Sendable {
    /// One maintenance run; returns the `maintain` payload (envelope `summary`).
    typealias Worker = @Sendable (@escaping @Sendable () -> Bool) throws -> JSONValue
    typealias Event = @Sendable (String, [String: JSONValue]) -> Void
    /// Modification time of the settings file; `nil` when it does not exist.
    typealias SettingsStamp = @Sendable () -> Date?

    static let statusFile = "default-docker-status.json"

    private let lock = NSLock()
    private let statusURL: URL
    private let interval: TimeInterval
    private let worker: Worker
    private let settingsStamp: SettingsStamp
    private let event: Event
    private var running: DispatchGroup?
    private var stopped = false
    private var timer: DispatchSourceTimer?
    private var lastStatus: JSONValue?
    /// Settings stamp seen when a run reported `disabled`; no runs until it changes.
    private var disabledAt: Date??

    init(stateDirectory: URL, interval: TimeInterval = 60, worker: Worker? = nil,
         settingsStamp: SettingsStamp? = nil, event: @escaping Event) {
        statusURL = stateDirectory.appendingPathComponent(Self.statusFile)
        self.interval = interval
        self.event = event
        self.worker = worker ?? Self.cliWorker(stateDirectory: stateDirectory)
        let settings = stateDirectory.appendingPathComponent("config/default-docker.yaml")
        self.settingsStamp = settingsStamp ?? {
            (try? FileManager.default.attributesOfItem(atPath: settings.path))?[.modificationDate] as? Date
        }
        lastStatus = Self.readStatus(at: statusURL)
    }

    func start() {
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "vzctl.default-docker.timer"))
        let shouldStart = lock.withLock { () -> Bool in
            guard timer == nil, !stopped else { return false }
            timer = source
            return true
        }
        guard shouldStart else { return }
        source.schedule(deadline: .now() + interval, repeating: interval)
        source.setEventHandler { [weak self] in self?.tick() }
        source.resume()
    }

    /// Cancels the timer and waits briefly for a running maintenance.
    func stop() {
        let (source, run) = lock.withLock { () -> (DispatchSourceTimer?, DispatchGroup?) in
            stopped = true
            defer { timer = nil }
            return (timer, running)
        }
        source?.cancel()
        _ = run?.wait(timeout: .now() + 5)
    }

    /// Starts one run unless one is active, the controller stopped, or the VM
    /// is disabled and its settings have not changed since.
    func tick() {
        let stamp = settingsStamp()
        let run: DispatchGroup? = lock.withLock {
            guard !stopped, running == nil, disabledAt != .some(stamp) else { return nil }
            let group = DispatchGroup()
            group.enter()
            running = group
            return group
        }
        guard let run else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { run.leave() }
            let status: JSONValue
            do { status = Self.publicStatus(try worker { [self] in lock.withLock { stopped } }) }
            catch {
                status = .object(["state": .string("Degraded"), "reason": .string(Self.reason(for: error))])
            }
            finish(status, stamp: stamp)
        }
    }

    private func finish(_ status: JSONValue, stamp: Date?) {
        let changed = lock.withLock { () -> Bool in
            running = nil
            guard !stopped else { return false }
            disabledAt = status.fields?["state"] == .string("disabled") ? .some(stamp) : nil
            let changed = Self.semantic(lastStatus) != Self.semantic(status)
            lastStatus = status
            persist(status)
            return changed
        }
        if changed { event("docker.default.status.changed", ["status": status]) }
    }

    private static func reason(for error: Error) -> String {
        switch error {
        case JobProcessError.timedOut: "MaintainDeadlineExceeded"
        case JobProcessError.cancelled: "MaintainCancelled"
        default: "MaintainFailed"
        }
    }

    /// The parts whose change is worth an event; times and byte counts are not.
    private static func semantic(_ status: JSONValue?) -> JSONValue? {
        guard let object = status?.fields else { return nil }
        return .object(object.filter { ["state", "actions", "keptBecause", "reason"].contains($0.key) })
    }

    /// `state` is what the VM is after the run: `running`, `stopped` (also
    /// after an idle stop), `missing`, `disabled`, …; failures are `Degraded`.
    static func publicStatus(_ payload: JSONValue) -> JSONValue {
        guard let run = payload.fields, case let .array(actions)? = run["actions"] else {
            return .object(["state": .string("Degraded"), "reason": .string("InvalidStatus")])
        }
        let state: String
        if case let .string(skipped)? = run["skipped"] { state = skipped }
        else { state = actions.contains(.string("stop")) ? "stopped" : "running" }
        var status: [String: JSONValue] = ["state": .string(state), "actions": .array(actions)]
        for key in ["at", "keptBecause", "reclaimed", "message"] { status[key] = run[key] }
        return .object(status)
    }

    private func persist(_ status: JSONValue) {
        let record: JSONValue = .object([
            "lastStatus": status,
            "lastAttemptAt": .number(Date().timeIntervalSince1970.rounded(.down)),
        ])
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? data.write(to: statusURL, options: [.atomic])
        _ = chmod(statusURL.path, 0o600)
    }

    private static func readStatus(at url: URL) -> JSONValue? {
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        return record.fields?["lastStatus"]
    }

    private static func cliWorker(stateDirectory: URL) -> Worker {
        { cancelled in
            let result = try JobProcessRunner.run(
                executable: RestJobRunner(stateDirectory: stateDirectory).resolveVzctl(),
                arguments: ["docker", "default", "maintain", "--format", "json"],
                environment: RestJobRunner.jobEnvironment(stateDirectory: stateDirectory, overrides: [:]),
                timeout: 1_500, stdoutLimit: 1_048_576, stderrLimit: 65_536, cancelled: cancelled
            )
            guard let data = result.stdout.data(using: .utf8),
                  let envelope = try? JSONDecoder().decode(JSONValue.self, from: data),
                  envelope.fields?["status"] == .string("ok"),
                  let summary = envelope.fields?["summary"]
            else { throw ReconcileRPCError.invalid("default docker maintain failed") }
            return summary
        }
    }
}

private extension JSONValue {
    /// The members of an object; `nil` for any other value.
    var fields: [String: JSONValue]? {
        if case let .object(fields) = self { fields } else { nil }
    }
}
