import Foundation
import VzDaemonKit

/// Stack routes (`/v1/stacks/...`): plan/apply/down jobs, status and debug tools.
extension RestRouter {
    // MARK: - Stacks

    func routeStacks(
        request: RestHTTPRequest,
        method: String,
        rest: [String]
    ) throws -> RestHTTPResponse {
        if rest.count == 1 {
            if method == "GET" {
                let rows = try database.listStacks().map(\.json)
                return try RestHTTPResponse.jsonValue(200, .object(["stacks": .array(rows)]))
            }
            if method == "POST" {
                return try createStack(request)
            }
        }
        guard rest.count >= 2 else { throw RestRouteError(404, .notFound, "stack route") }
        let stackId = rest[1]
        guard let stack = try database.getStack(id: stackId) else {
            throw RestRouteError(404, .notFound, "stack not found")
        }

        if rest.count == 2 {
            if method == "GET" {
                return try RestHTTPResponse.jsonValue(200, stack.json)
            }
            if method == "DELETE" {
                try server?.controllerReconciler.unregister(configPath: RestStackStore.configURL(for: stack.path).path)
                try database.deleteStackSourcesSettings(stackID: stackId)
                try database.deleteStack(id: stackId)
                server?.stackRegistryChanged(stackId, change: "removed")
                return RestHTTPResponse.empty(204)
            }
        }

        if rest.count >= 3, rest[2] == "config" || rest[2] == "diagram" {
            let config = rest[2] == "config"
            let url = config ? RestStackStore.configURL(for: stack.path) : RestStackStore.diagramURL(for: stack.path)
            if rest.count == 3 {
                if method == "GET" {
                    return try RestStackStore.readDocument(at: url, contentType: config ? "text/yaml" : "application/json")
                }
                if method == "PUT" {
                    try RestStackStore.writeDocument(Data(bodyText(request).utf8), at: url)
                    return try RestHTTPResponse.jsonValue(200, .object(["ok": .bool(true)]))
                }
            }
            if rest.count == 4, rest[3] == "if-current", method == "PUT" {
                guard let revision = request.query["revision"],
                      revision.wholeMatch(of: /[0-9a-f]{64}/) != nil || revision == "missing" else {
                    throw RestRouteError(400, .badRequest, "Expected a SHA-256 revision or missing")
                }
                guard String(data: request.body, encoding: .utf8) != nil else {
                    throw RestRouteError(400, .badRequest, "UTF-8 body required")
                }
                try RestStackStore.writeDocument(request.body, at: url, expected: revision)
                return try RestHTTPResponse.jsonValue(200, .object([
                    "ok": .bool(true), "revision": .string(RestStackStore.revision(request.body))
                ]))
            }
        }

        if rest.count >= 3, rest[2] == "sources" {
            return try routeStackSources(request: request, method: method, stack: stack, rest: Array(rest.dropFirst(3)))
        }

        if rest.count == 3 {
            switch (rest[2], method) {
            case ("jobs", "GET"):
                return try RestHTTPResponse.jsonValue(200, jobs.recentJobs(stack: stack))
            case ("vm-config", "GET"):
                return try workerJSON(["stack", "vm", "config", "-C", stack.path, "--format", "json"])
            case ("validate", "POST"):
                return try workerJSON(["validate", "-C", stack.path, "--format", "json"])
            case ("diff", "GET"):
                return try workerJSON(["diff", "-C", stack.path, "--format", "json"])
            case ("purge-plan", "GET"):
                return try workerJSON(["down", "-C", stack.path, "--purge", "--dry-run", "--format", "json"])
            case ("status", "GET"):
                let cached = try statusCache.get(
                    path: stack.path, config: try? Data(contentsOf: RestStackStore.configURL(for: stack.path))
                ) {
                    try RestStatusBundle.build(path: stack.path, jobs: jobs, rpcVMs: { try self.rpcResult("vm.list") },
                                               inspectStack: { try self.database.stackState(stackID: $0) })
                }
                guard case var .object(bundle) = cached else { throw RestRouteError(500, .internalError, "invalid stack status") }
                // The CLI snapshot is cached. Jobs, journal and lease must be visible immediately.
                RestStatusBundle.refreshApply(in: &bundle) { try self.database.stackState(stackID: $0) }
                bundle["activeJob"] = jobs.activeStackJob(projectID: stack.id, path: stack.path, registrationID: stack.registrationID)
                return try RestHTTPResponse.jsonValue(200, .object(bundle))
            case ("up", "POST"):
                return try startStackJob(kind: "up", stack: stack, body: request.body)
            case ("apply", "POST"):
                return try startStackJob(kind: "apply", stack: stack, body: request.body)
            // An older server may ignore an unfamiliar field on /apply.
            // A distinct path makes a confirmed recovery fail closed there.
            case ("recover", "POST"):
                return try startStackJob(kind: "apply", stack: stack, body: request.body, requireJournalID: true)
            // A legacy /down route could ignore a plan ID or a dry-run flag.
            case ("down", "POST"), ("purge", "POST"):
                guard request.query.isEmpty else {
                    throw RestRouteError(400, .badRequest, "expected options in the JSON body")
                }
                return try startStackJob(kind: "down", stack: stack, body: request.body, requirePlanID: rest[2] == "purge")
            default:
                break
            }
        }

        if rest.count == 4, rest[2] == "vm-config", method == "PATCH" {
            let id = rest[3]
            guard id.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,62}\/[A-Za-z0-9][A-Za-z0-9._-]{0,62}/) != nil else {
                throw RestRouteError(400, .badRequest, "expected project/vm")
            }
            return try workerJSON(["stack", "vm", "edit", id, "-C", stack.path, "--format", "json"], stdin: request.body)
        }
        if rest.count >= 4, rest[2] == "debug" {
            return try routeStackDebug(
                stackPath: stack.path,
                method: method,
                rest: Array(rest.dropFirst(3)),
                request: request
            )
        }
        throw RestRouteError(404, .notFound, "stack sub-route")
    }

    func routeStackDebug(
        stackPath: String,
        method: String,
        rest: [String],
        request: RestHTTPRequest
    ) throws -> RestHTTPResponse {
        var base = ["debug"]
        let common = ["-C", stackPath, "--format", "json"]
        if (rest == ["sources"] || rest == ["sources", "list"]), method == "GET" {
            if let source = request.query["type"], !source.isEmpty {
                base += ["sources", "list", "--type", source]
            } else {
                base += ["sources", "list"]
            }
            return try workerJSON(base + common)
        }
        if rest == ["doctor"], method == "GET" {
            base.append("doctor")
            return try workerJSON(base + common)
        }
        if rest == ["postgres", "query"] || rest == ["mysql", "query"], method == "POST" {
            let obj = try bodyObject(request)
            guard case let .string(sql)? = obj["sql"], !sql.isEmpty else {
                throw RestRouteError(400, .badRequest, "sql required")
            }
            base += rest
            appendDebugQueryFlags(&base, obj: obj, request: request)
            base += common + ["--", sql]
            return try workerJSON(base)
        }
        if rest == ["nats", "streams"], method == "GET" {
            base += ["nats", "streams"]
            if let source = request.query["source"], !source.isEmpty {
                base += ["--source", source]
            }
            return try workerJSON(base + common)
        }
        if rest == ["nats", "sub"], method == "POST" {
            let obj = try bodyObject(request)
            guard case let .string(subject)? = obj["subject"], !subject.isEmpty else {
                throw RestRouteError(400, .badRequest, "subject required")
            }
            base += ["nats", "sub", "--subject", subject]
            appendDebugNatsFlags(&base, obj: obj, request: request)
            return try workerJSON(base + common)
        }
        if rest == ["nats", "kv", "get"], method == "POST" {
            let obj = try bodyObject(request)
            guard case let .string(bucket)? = obj["bucket"], !bucket.isEmpty else {
                throw RestRouteError(400, .badRequest, "bucket required")
            }
            guard case let .string(key)? = obj["key"], !key.isEmpty else {
                throw RestRouteError(400, .badRequest, "key required")
            }
            base += ["nats", "kv", "get", "--bucket", bucket, "--key", key]
            if let source = optionalString(obj["source"]) ?? request.query["source"] {
                base += ["--source", source]
            }
            return try workerJSON(base + common)
        }
        if rest == ["nats", "kv", "watch"], method == "POST" {
            let obj = try bodyObject(request)
            guard case let .string(bucket)? = obj["bucket"], !bucket.isEmpty else {
                throw RestRouteError(400, .badRequest, "bucket required")
            }
            base += ["nats", "kv", "watch", "--bucket", bucket]
            if let key = optionalString(obj["key"]) {
                base += ["--key", key]
            }
            appendDebugNatsFlags(&base, obj: obj, request: request)
            return try workerJSON(base + common)
        }
        throw RestRouteError(404, .notFound, "stack debug route")
    }

    func appendDebugQueryFlags(
        _ base: inout [String],
        obj: [String: JSONValue],
        request: RestHTTPRequest
    ) {
        if let source = optionalString(obj["source"]) ?? request.query["source"] {
            base += ["--source", source]
        }
        if let maxRows = optionalInt(obj["maxRows"]) {
            base += ["--max-rows", String(maxRows)]
        }
        if let timeoutMs = optionalInt(obj["timeoutMs"]) {
            base += ["--timeout-ms", String(timeoutMs)]
        }
    }

    func appendDebugNatsFlags(
        _ base: inout [String],
        obj: [String: JSONValue],
        request: RestHTTPRequest
    ) {
        if let source = optionalString(obj["source"]) ?? request.query["source"] {
            base += ["--source", source]
        }
        if let count = optionalInt(obj["count"]) {
            base += ["--count", String(count)]
        }
        if let timeoutMs = optionalInt(obj["timeoutMs"]) {
            base += ["--timeout-ms", String(timeoutMs)]
        }
    }

    func createStack(_ request: RestHTTPRequest) throws -> RestHTTPResponse {
        let obj = try bodyObject(request)
        guard case let .string(path)? = obj["path"], !path.isEmpty, !path.utf8.contains(0) else {
            throw RestRouteError(400, .badRequest, "path required")
        }
        let name: String
        if case let .string(n)? = obj["name"], !n.isEmpty {
            name = n
        } else {
            name = URL(fileURLWithPath: path).lastPathComponent
        }
        if obj["create"] == .bool(true) {
            try initializeStackIfMissing(path: path, name: name)
        }
        let record: StackRegistryRecord
        if case let .string(id)? = obj["id"], !id.isEmpty {
            record = try database.upsertStack(.init(
                id: id, path: path, name: name, openedAt: ISO8601DateFormatter().string(from: Date())
            ))
        } else {
            var (registered, added) = try database.registerStack(path: path, name: name)
            if !added {
                registered.name = name
                registered.openedAt = ISO8601DateFormatter().string(from: Date())
                registered = try database.upsertStack(registered)
            }
            record = registered
        }
        server?.stackRegistryChanged(record.id, change: "registered")
        return try RestHTTPResponse.jsonValue(201, record.json)
    }

    private func initializeStackIfMissing(path: String, name: String) throws {
        // Opening an existing stack must work even in a read-only directory.
        let config = RestStackStore.configURL(for: path)
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: config.path, isDirectory: &directory) {
            guard !directory.boolValue else {
                throw RestRouteError(400, .badRequest, "\(config.lastPathComponent) is a directory")
            }
            return
        }
        guard !name.utf8.contains(0) else {
            throw RestRouteError(400, .badRequest, "invalid project name")
        }
        // Only REST registers the stack, using the caller's registry ID.
        let result = try jobs.runSync(arguments: [
            "stack", "init", "-C", path, "--name", name, "--no-register", "--format", "json",
        ])
        guard let envelope = try? JSONDecoder().decode([String: JSONValue].self, from: Data(result.stdout.utf8)),
              envelope["command"] == .string("stack.init") else {
            throw RestRouteError(500, .internalError, "invalid response from vzctl stack init")
        }
        guard result.exitCode == 0, envelope["status"] == .string("ok") else {
            if case let .array(issues)? = envelope["errors"],
               let message = issues.first?.objectFields?["message"]?.stringValue {
                throw RestRouteError(400, .badRequest, message)
            }
            let message = envelope["error"]?.objectFields?["message"]?.stringValue ?? "vzctl stack init failed"
            throw RestRouteError(400, .badRequest, message)
        }
    }

    func startStackJob(kind: String, stack: StackRegistryRecord, body: Data,
                       requireJournalID: Bool = false, requirePlanID: Bool = false) throws -> RestHTTPResponse {
        // A malformed recovery request must never fall back to a plain apply.
        let obj: [String: JSONValue]
        if body.isEmpty {
            obj = [:]
        } else if let fields = try? JSONDecoder().decode([String: JSONValue].self, from: body) {
            obj = fields
        } else {
            throw RestRouteError(400, .badRequest, "JSON object required")
        }
        // A misspelled journalId must not become an unpinned recovery.
        if kind == "apply", !Set(obj.keys).isSubset(of: ["force", "resume", "abort", "journalId"]) {
            throw RestRouteError(400, .badRequest, "expected force, resume, abort or journalId")
        }
        for key in ["force", "resume", "abort", "purge"] where obj[key] != nil && optionalBool(obj[key]) == nil {
            throw RestRouteError(400, .badRequest, "\(key) must be a boolean")
        }
        let resume = obj["resume"] == .bool(true)
        let abort = obj["abort"] == .bool(true)
        guard !(resume && abort) else {
            throw RestRouteError(400, .badRequest, "resume and abort are mutually exclusive")
        }
        if requireJournalID && obj["journalId"] == nil {
            throw RestRouteError(400, .badRequest, "recover requires journalId")
        }
        var args = [kind, "-C", stack.path, "--format", "json", "--progress", "plain"]
        var operation = kind
        if requirePlanID {
            guard kind == "down", obj.count == 1, case let .string(id)? = obj["planId"],
                  id.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
                throw RestRouteError(400, .badRequest, "purge requires exactly one valid planId")
            }
            args += ["--purge", "--plan-id", id]
            operation = "purge"
        } else if kind == "down" {
            guard Set(obj.keys).isSubset(of: ["purge"]) else {
                throw RestRouteError(400, .badRequest, "use GET purge-plan for preview or POST purge with planId")
            }
            if optionalBool(obj["purge"]) == true { args.append("--purge"); operation = "purge" }
        } else {
            if optionalBool(obj["force"]) == true { args.append("--force") }
            if resume { args.append("--resume"); operation = "resume" }
            if abort { args.append("--abort"); operation = "abort" }
        }
        if let value = obj["journalId"] {
            guard kind == "apply", resume || abort,
                  case let .string(id) = value, JournalRecord.isValidID(id) else {
                throw RestRouteError(400, .badRequest, "journalId requires a valid ID and apply with resume or abort")
            }
            args += ["--journal-id", id]
        }
        let scope = RestStackJobScope(stack: stack, operation: operation)
        let jobId = try jobs.start(kind: "stack.\(kind)", arguments: args, stack: scope)
        return try RestHTTPResponse.jsonValue(202, .object(["jobId": .string(jobId)]))
    }
}
