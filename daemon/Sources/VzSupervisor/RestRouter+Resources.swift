import Foundation
import VzDaemonKit

/// Net, image and project (Docker) routes.
extension RestRouter {
    // MARK: - Nets

    func routeNets(
        request: RestHTTPRequest,
        method: String,
        rest: [String]
    ) throws -> RestHTTPResponse {
        if rest.count == 1 {
            if method == "GET" { return try rpcOK("net.list") }
            if method == "POST" {
                let obj = try bodyObject(request)
                return try rpcOK("net.create", params: .object(obj))
            }
        }
        if rest.count == 2, rest[1] == "default" {
            if method == "GET" { return try rpcOK("net.default.show") }
            if method == "PUT" {
                let obj = try bodyObject(request)
                return try rpcOK("net.default.set", params: .object(obj))
            }
        }
        guard rest.count >= 2 else { throw RestRouteError(404, .notFound, "net route") }
        let name = decodePathSegment(rest[1])
        if rest.count == 2, method == "DELETE" {
            var params: [String: JSONValue] = ["name": .string(name)]
            if let project = request.query["project"], !project.isEmpty {
                params["project"] = .string(project)
            }
            return try rpcOK("net.delete", params: .object(params))
        }
        if rest.count == 3, rest[2] == "attach", method == "POST" {
            var obj = try bodyObject(request)
            obj["network"] = .string(name)
            return try rpcOK("net.attach", params: .object(obj))
        }
        if rest.count == 3, rest[2] == "detach", method == "POST" {
            var obj = try bodyObject(request)
            obj["network"] = .string(name)
            return try rpcOK("net.detach", params: .object(obj))
        }
        throw RestRouteError(404, .notFound, "net sub-route")
    }

    // MARK: - Images

    func routeImages(
        request: RestHTTPRequest,
        method: String,
        rest: [String]
    ) throws -> RestHTTPResponse {
        if rest.count == 1, method == "GET" {
            return try workerJSON(["image", "list", "--format", "json"])
        }
        guard rest.count == 3, method == "POST" else {
            throw RestRouteError(404, .notFound, "image route")
        }
        let alias = rest[1]
        let action = rest[2]
        guard ["pull", "bake", "seal", "rebake"].contains(action) else {
            throw RestRouteError(404, .notFound, "unknown image action")
        }
        var arguments = ["image", action, alias]
        if action == "bake" || action == "seal" || action == "rebake" {
            let body = try bodyObject(request)
            guard case let .string(tag)? = body["tag"], !tag.isEmpty else {
                throw RestRouteError(400, .badRequest, "image \(action) requires body.tag")
            }
            arguments += ["--tag", tag]
            if action == "rebake" {
                // rebake always forces bake+seal
            } else if case let .bool(force)? = body["force"], force {
                arguments.append("--force")
            }
        }
        arguments += ["--format", "json"]
        let jobId = try jobs.start(
            kind: "image.\(action)",
            arguments: arguments
        )
        return try RestHTTPResponse.jsonValue(202, .object(["jobId": .string(jobId)]))
    }

    // MARK: - Docker / projects

    func routeProjects(
        request: RestHTTPRequest,
        method: String,
        rest: [String]
    ) throws -> RestHTTPResponse {
        guard rest.count >= 2 else { throw RestRouteError(404, .notFound, "project route") }
        let project = rest[1]
        guard Self.isSafeProjectName(project) else {
            throw RestRouteError(400, .badRequest, "invalid project name")
        }

        if rest.count >= 3, rest[2] == "containers" {
            if rest.count == 3 {
                if method == "GET" {
                    return try workerJSON([
                        "docker", "ps", "--project", project, "--all", "--no-start", "--format", "json",
                    ])
                }
                if method == "POST" {
                    struct Run: Decodable {
                        let image: String
                        let name: String?
                        let env: [String]?
                        let ports: [String]?
                        let cmd: [String]?
                    }
                    guard let input = try? JSONDecoder().decode(Run.self, from: request.body) else {
                        throw RestRouteError(400, .badRequest, "invalid container run fields")
                    }
                    let options = [input.image] + [input.name].compactMap { $0 } + (input.env ?? []) + (input.ports ?? [])
                    guard options.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.utf8.contains(0) }),
                          (input.cmd ?? []).allSatisfy({ !$0.utf8.contains(0) }) else {
                        throw RestRouteError(400, .badRequest, "invalid container run argument")
                    }
                    var args = ["docker", "run", "--project", project, "--format", "json"]
                    if let name = input.name { args += ["--name", name] }
                    for entry in input.env ?? [] { args += ["--env", entry] }
                    for port in input.ports ?? [] { args += ["-p", port] }
                    args += ["--image", input.image]
                    // Global CLI flags are parsed before this boundary. The guest
                    // command must keep its own --project and --format arguments.
                    if let cmd = input.cmd, !cmd.isEmpty {
                        args += ["--"] + cmd
                    }
                    return try workerJSON(args)
                }
            }
            if rest.count == 4 {
                let containerId = rest[3]
                if method == "GET" {
                    return try workerJSON([
                        "docker", "inspect", "--project", project, containerId, "--no-start", "--format", "json",
                    ])
                }
            }
            if rest.count == 5, method == "POST" {
                let containerId = rest[3]
                let action = rest[4]
                guard ["start", "stop", "restart"].contains(action) else {
                    throw RestRouteError(404, .notFound, "container action")
                }
                return try workerJSON([
                    "docker", action, "--project", project, containerId, "--format", "json",
                ])
            }
        }

        if rest.dropFirst(2) == ["oidc", "secret", "capabilities"], method == "GET" {
            return try RestHTTPResponse.jsonValue(200, .object(["staging": .number(1)]))
        }
        if rest.dropFirst(2) == ["oidc", "secret"] {
            do {
                if method == "POST" {
                    guard let upload = try? JSONDecoder().decode(ProjectSecretUpload.self, from: request.body),
                          !upload.content.isEmpty else { throw RestRouteError(400, .badRequest, "invalid secret upload") }
                    let directory = try ScopedDirectory.projectSecrets(state: stateDirectory, project: project, create: false)
                    try directory.fill(upload)
                    return try RestHTTPResponse.jsonValue(200, .object(["slot": .string(upload.slot.uuidString)]))
                }
                if method == "PUT" {
                    let content: String
                    if request.headers["content-type"]?.lowercased().hasPrefix("text/plain") == true {
                        guard let raw = String(data: request.body, encoding: .utf8) else {
                            throw RestRouteError(400, .badRequest, "UTF-8 body required")
                        }
                        content = raw
                    } else { content = try bodyText(request) }
                    let directory = try ScopedDirectory.projectSecrets(state: stateDirectory, project: project, create: true)
                    try directory.withLock(".uplink-secret.lock") {
                        try directory.stage(content, as: "uplink-secret").commit()
                    }
                    return try RestHTTPResponse.jsonValue(200, .object(["ok": .bool(true)]))
                }
            } catch let error as RestRouteError { throw error }
            catch SettingsError.busy { throw RestRouteError(409, .conflict, "secret file is busy") }
            catch is SettingsError { throw RestRouteError(400, .badRequest, "invalid secret destination") }
            catch let error as POSIXError where [.ENOENT, .ELOOP, .ENOTDIR].contains(error.code) {
                throw RestRouteError(400, .badRequest, "invalid secret destination")
            } catch { throw RestRouteError(500, .internalError, "cannot store project secret") }
        }

        throw RestRouteError(404, .notFound, "project sub-route")
    }

    /// Project names become path components (`projects/{project}/…`): reject
    /// traversal, separators and control characters (DNS-label-like charset).
    static func isSafeProjectName(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 63, value != ".", value != ".." else { return false }
        guard let first = value.unicodeScalars.first,
              CharacterSet.alphanumerics.contains(first), first.isASCII
        else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII
                && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" || scalar == ".")
        } && !value.contains("..")
    }
}
