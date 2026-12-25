import Darwin
import Foundation
import VzDaemonKit

final class RestRouter: @unchecked Sendable {
    weak var server: SupervisorServer?
    let jobs: RestJobRunner
    let database: StateDatabase
    let stateDirectory: URL
    let statusCache = RestStatusCache()
    /// Set by the supervisor; `nil` answers source routes with 503.
    var sourceWatcher: SourceWatcher?

    init(jobs: RestJobRunner, database: StateDatabase, stateDirectory: URL) {
        self.jobs = jobs
        self.database = database
        self.stateDirectory = stateDirectory
    }

    /// Returns true if the connection was taken over for streaming (SSE).
    func handleStreaming(request: RestHTTPRequest, client: Int32) -> Bool {
        let segments = RestHTTP.pathSegments(request.path)
        guard request.method == "GET", segments.count >= 2, segments[0] == "v1" else {
            return false
        }
        if segments.count == 2, segments[1] == "events" {
            streamEvents(request: request, client: client)
            return true
        }
        if segments.count == 4, segments[1] == "jobs", segments[3] == "log" {
            streamJobLog(jobId: segments[2], client: client)
            return true
        }
        if segments.count >= 8,
           segments[1] == "vms",
           segments[3] == "guest-services",
           segments[segments.count - 3] == "api",
           segments[segments.count - 2] == "logs",
           segments[segments.count - 1] == "sse"
        {
            streamGuestServiceLogs(
                vmId: segments[2],
                name: segments[4],
                request: request,
                client: client
            )
            return true
        }
        return false
    }

    func handle(_ request: RestHTTPRequest) -> RestHTTPResponse {
        do {
            let response = try route(request)
            if request.method != "GET", (200..<300).contains(response.status) { statusCache.invalidate() }
            return response
        } catch let error as RestRouteError {
            return (try? RestHTTPResponse.error(
                error.status,
                code: error.code,
                message: error.message,
                details: error.details
            )) ?? RestHTTPResponse.text(error.status, error.message)
        } catch let error as StackStoreError {
            return (try? RestHTTPResponse.error(
                404, code: .notFound, message: error.description
            )) ?? RestHTTPResponse.text(404, error.description)
        } catch {
            return (try? RestHTTPResponse.error(
                500,
                code: .internalError,
                message: String(describing: error)
            )) ?? RestHTTPResponse.text(500, String(describing: error))
        }
    }

    func route(_ request: RestHTTPRequest) throws -> RestHTTPResponse {
        let segments = RestHTTP.pathSegments(request.path)
        guard segments.first == "v1" else {
            throw RestRouteError(404, .notFound, "unknown path")
        }
        let rest = Array(segments.dropFirst())
        let method = request.method

        if rest == ["health"], method == "GET" {
            return try rpcOK("daemon.health")
        }
        if rest == ["version"], method == "GET" {
            return try rpcOK("daemon.version")
        }

        if rest.first == "jobs" {
            return try routeJobs(method: method, rest: rest)
        }
        if rest.first == "stacks" {
            return try routeStacks(request: request, method: method, rest: rest)
        }
        if rest.first == "vms" {
            return try routeVMs(request: request, method: method, rest: rest)
        }
        if rest.first == "nets" {
            return try routeNets(request: request, method: method, rest: rest)
        }
        if rest == ["ports"], method == "GET" {
            return try rpcOK("port.list")
        }
        if rest.first == "images" {
            return try routeImages(request: request, method: method, rest: rest)
        }
        if rest.first == "projects" {
            return try routeProjects(request: request, method: method, rest: rest)
        }
        if rest.first == "doctor", rest.count == 1, method == "GET" {
            return try workerJSON(["doctor", "--format", "json"])
        }
        if rest == ["services", "edge", "restart"], method == "POST" {
            return try workerJSON(["services", "restart", "edge", "--format", "json"])
        }
        if rest.first == "mcp" {
            return try routeMCP(request: request, method: method, rest: rest)
        }
        if rest.first == "certs" {
            return try routeCerts(method: method, rest: rest)
        }
        if rest.first == "dns" {
            return try routeDNS(request: request, method: method, rest: rest)
        }
        if rest.first == "oidc" {
            return try routeOIDC(request: request, method: method, rest: rest)
        }
        if rest.starts(with: ["docker", "default"]) {
            return try routeDefaultDocker(request: request, method: method, rest: rest)
        }
        if rest.first == "storage" {
            return try routeStorage(request: request, method: method, rest: rest)
        }
        if rest == ["host", "reboot"], method == "POST" {
            return try hostReboot()
        }

        throw RestRouteError(404, .notFound, "unknown path /\(request.path)")
    }

    // MARK: - Jobs

    func routeJobs(method: String, rest: [String]) throws -> RestHTTPResponse {
        if rest.count == 1, method == "GET" {
            return try RestHTTPResponse.jsonValue(200, jobs.recentJobs())
        }
        if rest.count == 3, rest[2] == "cancel", method == "POST" {
            guard jobs.get(rest[1]) != nil else {
                throw RestRouteError(404, .notFound, "job not found")
            }
            guard jobs.cancel(rest[1]) else {
                throw RestRouteError(409, .conflict, "job has already finished")
            }
            return try RestHTTPResponse.jsonValue(202, .object(["jobId": .string(rest[1])]))
        }
        guard rest.count == 2, method == "GET" else {
            throw RestRouteError(404, .notFound, "job route")
        }
        guard let job = jobs.get(rest[1]) else {
            throw RestRouteError(404, .notFound, "job not found")
        }
        return try RestHTTPResponse.jsonValue(200, job.json)
    }
}

struct RestRouteError: Error {
    var status: Int
    var code: RestErrorCode
    var message: String
    var details: [String: JSONValue]?

    init(
        _ status: Int,
        _ code: RestErrorCode,
        _ message: String,
        details: [String: JSONValue]? = nil
    ) {
        self.status = status
        self.code = code
        self.message = message
        self.details = details
    }
}
