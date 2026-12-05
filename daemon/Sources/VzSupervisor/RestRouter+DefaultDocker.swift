import Foundation
import VzDaemonKit

/// `/v1/docker/default…`: the host-global default Docker VM. Every route
/// runs the CLI, which owns validation, the settings file and the VM.
extension RestRouter {
    static let defaultDockerActions = ["ensure", "maintain", "stop"]

    func routeDefaultDocker(request: RestHTTPRequest, method: String, rest: [String]) throws -> RestHTTPResponse {
        let tail = Array(rest.dropFirst(2))
        switch (method, tail.first ?? "", tail.count) {
        case ("GET", _, 0):
            return try RestHTTPResponse.jsonValue(200, defaultDockerStatus())
        case ("GET", "config", 1):
            return try workerJSON(["docker", "default", "config", "show", "--format", "json"])
        case ("PUT", "config", 1):
            return try workerJSON(["docker", "default", "config", "replace", "--stdin", "--format", "json"],
                                  stdin: request.body)
        case ("POST", let action, 1) where Self.defaultDockerActions.contains(action):
            return try startDefaultDockerJob(action, request: request)
        case (_, _, 0), (_, "config", 1):
            throw RestRouteError(405, .badRequest, "method not allowed for this default docker route")
        case (_, let action, 1) where Self.defaultDockerActions.contains(action):
            throw RestRouteError(405, .badRequest, "default docker \(action) supports POST")
        default:
            throw RestRouteError(404, .notFound, "default docker route")
        }
    }

    /// `docker default status` plus the controller's last run as
    /// `summary.controller` (`null` before the first run).
    private func defaultDockerStatus() throws -> JSONValue {
        let value = try workerResult(["docker", "default", "status", "--format", "json"])
        guard case var .object(envelope) = value, case var .object(summary)? = envelope["summary"] else {
            return value
        }
        let file = stateDirectory.appendingPathComponent(DefaultDockerController.statusFile)
        summary["controller"] = (try? Data(contentsOf: file))
            .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) } ?? .null
        envelope["summary"] = .object(summary)
        return .object(envelope)
    }

    /// Lifecycle as a job; one default-VM job at a time. `maintain` takes
    /// `{"now": true, "dryRun": true}`.
    private func startDefaultDockerJob(_ action: String, request: RestHTTPRequest) throws -> RestHTTPResponse {
        var arguments = ["docker", "default", action]
        if action == "maintain", !request.body.isEmpty {
            let body = try bodyObject(request)
            if body["now"] == .bool(true) { arguments.append("--now") }
            if body["dryRun"] == .bool(true) { arguments.append("--dry-run") }
        }
        let scope = RestStackJobScope(projectID: "default", projectPath: "default-docker-vm", operation: action)
        let jobId = try jobs.start(kind: "docker.default.\(action)", arguments: arguments + ["--format", "json"],
                                   stack: scope)
        return try RestHTTPResponse.jsonValue(202, .object(["jobId": .string(jobId)]))
    }
}
