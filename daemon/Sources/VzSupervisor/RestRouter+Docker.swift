import Foundation
import VzDaemonKit

/// `/v1/projects/{project}/{containers,images,volumes}…`: the Docker engine
/// of a project. Reads use `--no-start`, so they never start the default
/// Docker VM; every route runs the CLI and returns its envelope.
extension RestRouter {
    static let dockerResources: Set<String> = ["containers", "images", "volumes"]
    private static let maxLogLines = 5000

    /// `rest` starts with the resource, e.g. `["containers", id, "logs"]`.
    func routeDocker(request: RestHTTPRequest, method: String, project: String, rest: [String]) throws -> RestHTTPResponse {
        let name = rest.count > 1 ? try Self.dockerName(rest[1]) : ""
        let force = request.query["force"] == "true" ? ["--force"] : []
        func run(_ words: [String], start: Bool = true) throws -> RestHTTPResponse {
            try workerJSON(["docker", "--project", project] + (start ? [] : ["--no-start"]) + ["--format", "json"] + words)
        }
        switch (method, rest[0], rest.count, rest.count > 2 ? rest[2] : "") {
        case ("GET", "containers", 1, _): return try run(["ps", "--all"], start: false)
        case ("POST", "containers", 1, _): return try runContainer(request, project: project)
        case ("GET", "containers", 2, _): return try run(["inspect", name], start: false)
        case ("DELETE", "containers", 2, _): return try run(["rm"] + force + [name])
        case ("GET", "containers", 3, "logs"):
            let tail = request.query["tail"].map { Int($0) ?? 0 } ?? 500
            guard (1...Self.maxLogLines).contains(tail) else {
                throw RestRouteError(400, .badRequest, "tail must be 1 to \(Self.maxLogLines)")
            }
            return try run(["logs", "--tail", String(tail), name], start: false)
        case ("POST", "containers", 3, let action) where ["start", "stop", "restart"].contains(action):
            return try run([action, name])
        case ("GET", "images", 1, _): return try run(["image", "ls"], start: false)
        case ("DELETE", "images", 2, _): return try run(["image", "rm"] + force + [name])
        case ("POST", "images", 2, _) where name == "prune": return try run(["image", "prune"])
        case ("POST", "images", 2, _) where name == "pull":
            let image = try requestedName(request, key: "image")
            let jobId = try jobs.start(kind: "docker.image.pull", arguments: [
                "docker", "--project", project, "--format", "json", "image", "pull", image,
            ])
            return try RestHTTPResponse.jsonValue(202, .object(["jobId": .string(jobId)]))
        case ("GET", "volumes", 1, _): return try run(["volume", "ls"], start: false)
        case ("POST", "volumes", 1, _): return try run(["volume", "create", requestedName(request, key: "name")])
        case ("DELETE", "volumes", 2, _): return try run(["volume", "rm", name])
        default: throw RestRouteError(404, .notFound, "docker route")
        }
    }

    private func requestedName(_ request: RestHTTPRequest, key: String) throws -> String {
        guard let value = optionalString(try bodyObject(request)[key]) else {
            throw RestRouteError(400, .badRequest, "\(key) required")
        }
        return try Self.dockerName(value)
    }

    /// Container, image and volume names reach the CLI as one plain argument.
    private static func dockerName(_ value: String) throws -> String {
        guard !value.isEmpty, !value.hasPrefix("-"), !value.utf8.contains(0) else {
            throw RestRouteError(400, .badRequest, "invalid docker name")
        }
        return value
    }

    private func runContainer(_ request: RestHTTPRequest, project: String) throws -> RestHTTPResponse {
        struct Run: Decodable {
            let image: String
            let name: String?
            let env: [String]?
            let ports: [String]?
            let volumes: [String]?
            let cmd: [String]?
        }
        guard let input = try? JSONDecoder().decode(Run.self, from: request.body) else {
            throw RestRouteError(400, .badRequest, "invalid container run fields")
        }
        let options = [input.image] + [input.name].compactMap { $0 } + (input.env ?? []) + (input.ports ?? [])
            + (input.volumes ?? [])
        guard options.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.utf8.contains(0) }),
              (input.cmd ?? []).allSatisfy({ !$0.utf8.contains(0) }) else {
            throw RestRouteError(400, .badRequest, "invalid container run argument")
        }
        var args = ["docker", "run", "--project", project, "--format", "json"]
        if let name = input.name { args += ["--name", name] }
        for entry in input.env ?? [] { args += ["--env", entry] }
        for port in input.ports ?? [] { args += ["-p", port] }
        for volume in input.volumes ?? [] { args += ["-v", volume] }
        args += ["--image", input.image]
        // Global CLI flags are parsed before this boundary. The guest
        // command must keep its own --project and --format arguments.
        if let cmd = input.cmd, !cmd.isEmpty { args += ["--"] + cmd }
        return try workerJSON(args)
    }
}
