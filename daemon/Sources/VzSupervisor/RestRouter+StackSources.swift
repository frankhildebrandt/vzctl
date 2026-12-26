import Foundation
import VzDaemonKit

/// Git source routes (`/v1/stacks/{id}/sources…`): watcher snapshot, manual
/// fetch, update jobs, worktree actions and host-side settings.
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
            guard rest.count == 2 else {
                throw RestRouteError(404, .notFound, "stack sources route")
            }
            return try routeSourceWorktree(request, watcher: watcher, stack: stack, name: rest[0], action: rest[1])
        }
    }

    private func snapshot(_ watcher: SourceWatcher, stack: StackRegistryRecord) throws -> RestHTTPResponse {
        guard case var .object(snapshot) = watcher.snapshot(stack) else {
            throw RestRouteError(500, .internalError, "invalid sources snapshot")
        }
        snapshot["activeJob"] = jobs.activeStackJob(projectID: stack.id, path: stack.path, registrationID: stack.registrationID)
        return try RestHTTPResponse.jsonValue(200, .object(snapshot))
    }

    /// `{confirm?, trustHooks?}`: trusting stores the hash the user just saw,
    /// so later unconfirmed (auto) updates may run the same hooks.
    private func startSourcesUpdate(
        _ watcher: SourceWatcher, stack: StackRegistryRecord, body: [String: JSONValue]
    ) throws -> RestHTTPResponse {
        let trustHooks = body["trustHooks"]?.stringValue
        if body["trustHooks"] != nil {
            guard let trustHooks, SourceSettingsChange.validHash(trustHooks) else {
                throw RestRouteError(400, .badRequest, "trustHooks must be a SHA-256 hex hash")
            }
        }
        let confirm = optionalBool(body["confirm"]) ?? false
        let jobID = try watcher.startUpdate(stack, confirm: confirm, trustHooks: trustHooks)
        return try RestHTTPResponse.jsonValue(202, .object(["jobId": .string(jobID)]))
    }

    private func routeSourceWorktree(
        _ request: RestHTTPRequest, watcher: SourceWatcher, stack: StackRegistryRecord, name: String, action: String
    ) throws -> RestHTTPResponse {
        guard name.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,31}/) != nil else {
            throw RestRouteError(400, .badRequest, "invalid Git source name")
        }
        let arguments: [String]
        switch (action, request.method) {
        case ("branches", "GET"):
            let value = try sourceWorker("branches", name: name, stack: stack)
            return try RestHTTPResponse.jsonValue(200, value)
        case ("reset", "POST"):
            let body = try worktreeBody(request)
            guard body == ["confirm": .bool(true)] else {
                throw RestRouteError(400, .badRequest, "reset requires confirm: true")
            }
            arguments = []
        case ("switch", "POST"):
            let body = try worktreeBody(request)
            guard body.count == 1, let ref = body["ref"] else {
                throw RestRouteError(400, .badRequest, "switch requires a full branch ref or null")
            }
            switch ref {
            case .null:
                arguments = ["--return"]
            case let .string(value) where (value.hasPrefix("refs/heads/") || value.hasPrefix("refs/remotes/"))
                && value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }):
                arguments = ["--branch", value]
            default:
                throw RestRouteError(400, .badRequest, "switch requires a full branch ref or null")
            }
        default:
            throw RestRouteError(404, .notFound, "stack sources route")
        }

        let scope = RestStackJobScope(stack: stack, operation: "sources.\(action)")
        try jobs.withStackCommand(scope) {
            try watcher.withWorktreeMutation(stack) {
                _ = try sourceWorker(action, name: name, stack: stack, arguments: arguments)
            }
        }
        return try snapshot(watcher, stack: stack)
    }

    private func worktreeBody(_ request: RestHTTPRequest) throws -> [String: JSONValue] {
        guard let body = try? bodyObject(request) else {
            throw RestRouteError(400, .badRequest, "JSON object required")
        }
        return body
    }

    private func sourceWorker(
        _ action: String, name: String, stack: StackRegistryRecord, arguments: [String] = []
    ) throws -> JSONValue {
        let value = try workerResult(["stack", "sources", action, name, "-C", stack.path, "--format", "json"] + arguments)
        let envelope = value.objectFields
        guard envelope?["status"]?.stringValue == "ok" else {
            let error = envelope?["error"]?.objectFields
            let code = error?["kind"]?.stringValue.flatMap(RestErrorCode.init(rawValue:)) ?? .failedPrecondition
            let message = error?["message"]?.stringValue
                ?? envelope?["summary"]?.objectFields?["message"]?.stringValue
                ?? "Git source \(action) failed"
            throw RestRouteError(409, code, message)
        }
        return value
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
