import Foundation
import VzDaemonKit

/// Production wiring of [`SourceWatcher`]: stack registry and settings from
/// SQLite, `vzctl stack sources …` for Git work, REST jobs for updates.
extension SourceWatcher.Backend {
    static let fetchTimeout: TimeInterval = 600

    static func live(database: StateDatabase, jobs: RestJobRunner, stateDirectory: URL) -> Self {
        Self(
            stacks: { (try? database.listStacks()) ?? [] },
            configStamp: { path in
                let config = RestStackStore.configURL(for: path).path
                return (try? FileManager.default.attributesOfItem(atPath: config))?[.modificationDate] as? Date
            },
            run: { action, path, cancelled in
                try runSources(action: action, path: path, jobs: jobs, stateDirectory: stateDirectory, cancelled: cancelled)
            },
            startUpdate: { stack, confirm, trustedHooks in
                var arguments = ["stack", "sources", "update", "-C", stack.path, "--format", "json"]
                if confirm { arguments.append("--confirm") }
                if let trustedHooks { arguments += ["--trusted-hooks", trustedHooks] }
                let scope = RestStackJobScope(projectID: stack.id, projectPath: stack.path, operation: "sources.update")
                return try jobs.start(kind: "stack.sources.update", arguments: arguments, stack: scope)
            },
            jobOutcome: { id in outcome(of: jobs.get(id)) },
            settings: { id in (try? database.stackSourcesSettings(stackID: id)) ?? StackSourcesSettings() },
            saveSettings: { settings, id in try? database.saveStackSourcesSettings(settings, stackID: id) }
        )
    }

    private static func runSources(
        action: String, path: String, jobs: RestJobRunner, stateDirectory: URL,
        cancelled: @escaping @Sendable () -> Bool
    ) throws -> JSONValue {
        let result = try JobProcessRunner.run(
            executable: jobs.resolveVzctl(),
            arguments: ["stack", "sources", action, "-C", path, "--format", "json"],
            environment: RestJobRunner.jobEnvironment(stateDirectory: stateDirectory),
            timeout: action == "fetch" ? fetchTimeout : 60, cancelled: cancelled
        )
        guard let data = result.stdout.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { throw ReconcileRPCError.invalid("stack sources \(action) returned no JSON") }
        guard envelope.objectFields?["status"]?.stringValue == "ok" else {
            let message = envelope.objectFields?["summary"]?.objectFields?["message"]?.stringValue
            throw ReconcileRPCError.invalid(message ?? "stack sources \(action) failed")
        }
        return envelope
    }

    private static func outcome(of job: RestJob?) -> SourceWatcher.JobOutcome {
        guard let job else { return .failed("update job is no longer known") }
        switch job.status {
        case .queued, .running: return .running
        case .succeeded: return .succeeded(job.result)
        case .failed: return .failed(job.error ?? "update failed")
        }
    }
}
