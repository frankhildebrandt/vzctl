import Foundation
import VzDaemonKit

/// Pure projections of `stack sources` payloads for the watcher, its events
/// and the REST snapshot. No state, no side effects.
enum SourceWatcherSnapshot {
    /// What a finished update job means for the persisted `pending` marker.
    struct Finished {
        let result: String
        let reason: String?
        /// `nil` keeps the marker; `.some(nil)` clears it.
        let pending: JSONValue??
    }

    static func hasUpdate(_ status: JSONValue?) -> Bool {
        sources(status).contains { $0.objectFields?["state"]?.stringValue == "update_available" }
    }

    static func hasTemporaryCheckout(_ status: JSONValue?) -> Bool {
        sources(status).contains { $0.objectFields?["temporary_branch"]?.stringValue != nil }
    }

    /// The parts of a status worth an event: per source state, position and error.
    static func semantic(_ status: JSONValue?) -> JSONValue {
        .array(sources(status).map { source in
            let fields = source.objectFields ?? [:]
            return .object(fields.filter {
                ["name", "state", "branch", "head", "ahead", "behind", "dirty", "error",
                 "temporary_branch", "return_branch"].contains($0.key)
            })
        })
    }

    static func finishedUpdate(_ outcome: SourceWatcher.JobOutcome, at now: Date) -> Finished {
        switch outcome {
        case .running:
            return Finished(result: "running", reason: nil, pending: nil)
        case let .failed(error):
            return Finished(result: "failed", reason: error, pending: .some(marker("failed", reason: error, at: now)))
        case let .succeeded(payload):
            let fields = payload?.objectFields ?? [:]
            let result = fields["result"]?.stringValue ?? "unknown"
            let reason = fields["reason"]?.stringValue
            switch result {
            case "awaiting_confirmation":
                var pending = marker(result, reason: reason, at: now).objectFields ?? [:]
                pending["breaking"] = fields["breaking"] ?? .array([])
                pending["hooks_hash"] = fields["hooks_hash"] ?? .null
                return Finished(result: result, reason: reason, pending: .some(.object(pending)))
            case "applied":
                return Finished(result: result, reason: reason, pending: .some(nil))
            default:
                return Finished(result: result, reason: reason, pending: nil)
            }
        }
    }

    static func json(settings: StackSourcesSettings, tracked: SourceWatcher.Tracked) -> JSONValue {
        let iso = ISO8601DateFormatter()
        return .object([
            "autoApply": .bool(settings.autoApply),
            "pausedUntil": settings.pausedUntil.map { .string(iso.string(from: $0)) } ?? .null,
            "trustedHooksHash": settings.trustedHooksHash.map(JSONValue.string) ?? .null,
            "pending": settings.pending ?? .null,
            "pollSeconds": tracked.interval.map { .number($0) } ?? .null,
            "lastFetchAt": tracked.lastFetchAt.map { .string(iso.string(from: $0)) } ?? .null,
            "lastError": tracked.lastError.map(JSONValue.string) ?? .null,
            "updateJobId": tracked.updateJob.map(JSONValue.string) ?? .null,
            "sources": .array(sources(tracked.status)),
            "hooks": tracked.status?.objectFields?["hooks"] ?? .object([:]),
            "hooksHash": tracked.status?.objectFields?["hooks_hash"] ?? .null,
        ])
    }

    private static func marker(_ result: String, reason: String?, at now: Date) -> JSONValue {
        .object([
            "result": .string(result),
            "reason": reason.map(JSONValue.string) ?? .null,
            "since": .string(ISO8601DateFormatter().string(from: now)),
        ])
    }

    private static func sources(_ status: JSONValue?) -> [JSONValue] {
        if case let .array(sources)? = status?.objectFields?["sources"] { sources } else { [] }
    }
}

extension JSONValue {
    var objectFields: [String: JSONValue]? {
        if case let .object(fields) = self { fields } else { nil }
    }

    var stringValue: String? {
        if case let .string(value) = self { value } else { nil }
    }

    var numberValue: Double? {
        if case let .number(value) = self { value } else { nil }
    }
}
