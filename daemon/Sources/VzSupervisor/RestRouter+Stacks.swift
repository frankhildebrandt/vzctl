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
            case ("status", "GET"):
                let cached = try statusCache.get(
                    path: stack.path, config: try? Data(contentsOf: RestStackStore.configURL(for: stack.path))
                ) {
                    try RestStatusBundle.build(path: stack.path, jobs: jobs, rpcVMs: { try self.rpcResult("vm.list") },
                                               inspectStack: { try self.database.stackState(stackID: $0) })
                }
                guard case var .object(bundle) = cached else { throw RestRouteError(500, .internalError, "invalid stack status") }
                // The CLI snapshot is cached. Job admission and completion must be visible immediately.
                bundle["activeJob"] = jobs.activeStackJob(projectID: stack.id, path: stack.path)
                return try RestHTTPResponse.jsonValue(200, .object(bundle))
            case ("up", "POST"):
                return try startStackJob(kind: "up", stack: stack, body: request.body)
            case ("apply", "POST"):
                return try startStackJob(kind: "apply", stack: stack, body: request.body)
            case ("down", "POST"):
                return try startStackJob(kind: "down", stack: stack, body: request.body)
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
        if rest == ["postgres", "query"], method == "POST" {
            let obj = try bodyObject(request)
            guard case let .string(sql)? = obj["sql"], !sql.isEmpty else {
                throw RestRouteError(400, .badRequest, "sql required")
            }
            base += ["postgres", "query"]
            appendDebugQueryFlags(&base, obj: obj, request: request)
            base += common + ["--", sql]
            return try workerJSON(base)
        }
        if rest == ["mysql", "query"], method == "POST" {
            let obj = try bodyObject(request)
            guard case let .string(sql)? = obj["sql"], !sql.isEmpty else {
                throw RestRouteError(400, .badRequest, "sql required")
            }
            base += ["mysql", "query"]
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
        guard case let .string(path)? = obj["path"], !path.isEmpty else {
            throw RestRouteError(400, .badRequest, "path required")
        }
        let name: String
        if case let .string(n)? = obj["name"], !n.isEmpty {
            name = n
        } else {
            name = URL(fileURLWithPath: path).lastPathComponent
        }
        let id: String
        if case let .string(explicit)? = obj["id"], !explicit.isEmpty {
            id = explicit
        } else if let existing = try database.getStackByPath(path) {
            id = existing.id
        } else {
            id = RestStackStore.stackId(from: path, explicit: nil)
        }
        let createScaffold = optionalBool(obj["create"]) ?? false
        if createScaffold {
            try FileManager.default.createDirectory(
                atPath: path,
                withIntermediateDirectories: true
            )
            let config = RestStackStore.configURL(for: path)
            let yaml = """
            apiVersion: hypernetwork/v1
            kind: Environment
            metadata:
              name: \(name)
            spec:
              networks: {}
              vms: {}
            """
            try RestStackStore.createScaffold(yaml, at: config)
        }
        let record = StackRegistryRecord(
            id: id,
            path: path,
            name: name,
            openedAt: ISO8601DateFormatter().string(from: Date())
        )
        try database.upsertStack(record)
        return try RestHTTPResponse.jsonValue(201, record.json)
    }

    func startStackJob(kind: String, stack: StackRegistryRecord, body: Data) throws -> RestHTTPResponse {
        let obj = (try? JSONDecoder().decode(JSONValue.self, from: body)).flatMap { value -> [String: JSONValue]? in
            if case let .object(o) = value { return o }
            return nil
        } ?? [:]
        var args = [kind, "-C", stack.path, "--format", "json", "--progress", "plain"]
        var operation = kind
        if kind == "down" {
            if optionalBool(obj["purge"]) == true { args.append("--purge"); operation = "purge" }
        } else {
            if optionalBool(obj["force"]) == true { args.append("--force") }
            if optionalBool(obj["resume"]) == true { args.append("--resume"); operation = "resume" }
            if optionalBool(obj["abort"]) == true { args.append("--abort"); operation = "abort" }
        }
        let scope = RestStackJobScope(projectID: stack.id, projectPath: stack.path, operation: operation)
        let jobId = try jobs.start(kind: "stack.\(kind)", arguments: args, stack: scope)
        return try RestHTTPResponse.jsonValue(202, .object(["jobId": .string(jobId)]))
    }
}
