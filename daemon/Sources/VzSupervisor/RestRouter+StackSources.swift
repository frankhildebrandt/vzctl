import Foundation
import VzDaemonKit

/// Git source routes (`/v1/stacks/{id}/sources…`): watcher snapshot, manual
/// fetch, update jobs and the host-side switches (auto-apply, pause, trust).
extension RestRouter {
    func routeStackSources(
        request: RestHTTPRequest, method: String, stack: StackRegistryRecord, rest: [String]
    ) throws -> RestHTTPResponse {
        guard let watcher = sourceWatcher else {
            throw RestRouteError(503, .failedPrecondition, "source watcher is not running")
        }
        switch (rest, method) {
        case ([], "GET"):
            return try snapshot(watcher, stack: stack)
        case (["fetch"], "POST"):
            watcher.requestFetch(stackID: stack.id)
            watcher.tick()
            return RestHTTPResponse.empty(204)
        case (["update"], "POST"):
            return try startSourcesUpdate(watcher, stack: stack, body: bodyObject(request))
        case (["settings"], "PUT"):
            let changes = try SourceSettingsChange(bodyObject(request))
            _ = watcher.updateSettings(stackID: stack.id, changes.apply)
            return try snapshot(watcher, stack: stack)
        default:
            throw RestRouteError(404, .notFound, "stack sources route")
        }
    }

    private func snapshot(_ watcher: SourceWatcher, stack: StackRegistryRecord) throws -> RestHTTPResponse {
        guard case var .object(snapshot) = watcher.snapshot(stackID: stack.id) else {
            throw RestRouteError(500, .internalError, "invalid sources snapshot")
        }
        snapshot["activeJob"] = jobs.activeStackJob(projectID: stack.id, path: stack.path)
        return try RestHTTPResponse.jsonValue(200, .object(snapshot))
    }

    /// `{confirm?, trustHooks?}`: trusting stores the hash the user just saw,
    /// so later unconfirmed (auto) updates may run the same hooks.
    private func startSourcesUpdate(
        _ watcher: SourceWatcher, stack: StackRegistryRecord, body: [String: JSONValue]
    ) throws -> RestHTTPResponse {
        if let trust = body["trustHooks"] {
            guard let hash = trust.stringValue, SourceSettingsChange.validHash(hash) else {
                throw RestRouteError(400, .badRequest, "trustHooks must be a SHA-256 hex hash")
            }
            _ = watcher.updateSettings(stackID: stack.id) { $0.trustedHooksHash = hash }
        }
        let confirm = optionalBool(body["confirm"]) ?? false
        let jobID = try watcher.startUpdate(stack, confirm: confirm)
        return try RestHTTPResponse.jsonValue(202, .object(["jobId": .string(jobID)]))
    }
}

/// Validated body of `PUT /v1/stacks/{id}/sources/settings`. Absent keys keep
/// their value; `pausedUntil` is an ISO-8601 time, `"forever"` or `null` (resume).
struct SourceSettingsChange {
    var autoApply: Bool?
    var pausedUntil: Date??
    var trustedHooksHash: String??
    var dismissPending = false

    init(_ body: [String: JSONValue]) throws {
        let known: Set<String> = ["autoApply", "pausedUntil", "trustedHooksHash", "dismissPending"]
        if let unknown = body.keys.first(where: { !known.contains($0) }) {
            throw RestRouteError(400, .badRequest, "unknown settings field \(unknown)")
        }
        if let value = body["autoApply"] {
            guard case let .bool(flag) = value else { throw Self.invalid("autoApply must be a boolean") }
            autoApply = flag
        }
        if let value = body["pausedUntil"] { pausedUntil = .some(try Self.pause(value)) }
        if let value = body["trustedHooksHash"] {
            switch value {
            case .null: trustedHooksHash = .some(nil)
            case let .string(hash) where Self.validHash(hash): trustedHooksHash = .some(hash)
            default: throw Self.invalid("trustedHooksHash must be a SHA-256 hex hash or null")
            }
        }
        if let value = body["dismissPending"] {
            guard case let .bool(flag) = value else { throw Self.invalid("dismissPending must be a boolean") }
            dismissPending = flag
        }
    }

    func apply(_ settings: inout StackSourcesSettings) {
        if let autoApply { settings.autoApply = autoApply }
        if let pausedUntil { settings.pausedUntil = pausedUntil }
        if let trustedHooksHash { settings.trustedHooksHash = trustedHooksHash }
        if dismissPending { settings.pending = nil }
    }

    static func validHash(_ value: String) -> Bool {
        value.wholeMatch(of: /[0-9a-f]{64}/) != nil
    }

    private static func pause(_ value: JSONValue) throws -> Date? {
        switch value {
        case .null: return nil
        case .string("forever"): return .distantFuture
        case let .string(text):
            guard let date = ISO8601DateFormatter().date(from: text) else {
                throw invalid("pausedUntil must be an ISO-8601 time, \"forever\" or null")
            }
            return date
        default: throw invalid("pausedUntil must be an ISO-8601 time, \"forever\" or null")
        }
    }

    private static func invalid(_ message: String) -> RestRouteError {
        RestRouteError(400, .badRequest, message)
    }
}
