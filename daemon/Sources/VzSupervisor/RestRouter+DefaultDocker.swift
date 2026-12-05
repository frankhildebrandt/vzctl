import Foundation
import VzDaemonKit

/// `/v1/docker/default/…`: the host-global default Docker VM. Every route
/// runs the CLI, which owns validation and the settings file.
extension RestRouter {
    func routeDefaultDocker(request: RestHTTPRequest, method: String, rest: [String]) throws -> RestHTTPResponse {
        guard rest == ["docker", "default", "config"] else {
            throw RestRouteError(404, .notFound, "default docker route")
        }
        switch method {
        case "GET":
            return try workerJSON(["docker", "default", "config", "show", "--format", "json"])
        case "PUT":
            return try workerJSON(["docker", "default", "config", "replace", "--stdin", "--format", "json"],
                                  stdin: request.body)
        default:
            throw RestRouteError(405, .badRequest, "default docker config supports GET and PUT")
        }
    }
}
