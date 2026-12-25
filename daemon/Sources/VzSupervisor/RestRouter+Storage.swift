import Foundation
import VzDaemonKit

/// `/v1/storage…`: where VM disks and images live. The CLI owns placement
/// and moves; moves run as jobs, one at a time.
extension RestRouter {
    func routeStorage(request: RestHTTPRequest, method: String, rest: [String]) throws -> RestHTTPResponse {
        switch (method, rest.dropFirst().first ?? "", rest.count) {
        case ("GET", _, 1):
            return try workerJSON(["storage", "status", "--format", "json"])
        case ("POST", "default", 2):
            let body = try bodyObject(request)
            let migrate = optionalBool(body["migrate"]) == true
            return try startStorageJob(["default", volume(in: body)] + (migrate ? ["--migrate"] : []))
        case ("POST", "stacks", 3):
            return try startStorageJob(["move", rest[2], "--to", volume(in: bodyObject(request))])
        case (_, _, 1), (_, "default", 2), (_, "stacks", 3):
            throw RestRouteError(405, .badRequest, "method not allowed for this storage route")
        default:
            throw RestRouteError(404, .notFound, "storage route")
        }
    }

    private func volume(in body: [String: JSONValue]) throws -> String {
        guard let volume = optionalString(body["volume"]), !volume.isEmpty, !volume.hasPrefix("-") else {
            throw RestRouteError(400, .badRequest, "volume required")
        }
        return volume
    }

    private func startStorageJob(_ arguments: [String]) throws -> RestHTTPResponse {
        let scope = RestStackJobScope(projectID: "storage", projectPath: "storage", operation: arguments[0])
        let jobID = try jobs.start(kind: "storage.\(arguments[0])",
                                   arguments: ["storage"] + arguments + ["--format", "json"], stack: scope)
        return try RestHTTPResponse.jsonValue(202, .object(["jobId": .string(jobID)]))
    }
}
