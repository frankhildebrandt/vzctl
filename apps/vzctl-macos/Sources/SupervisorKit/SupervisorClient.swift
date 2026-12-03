import Foundation

public enum SupervisorMethod: String, Sendable {
    case get = "GET", post = "POST", put = "PUT", patch = "PATCH", delete = "DELETE"
}

public enum SupervisorResponse: Equatable, Sendable {
    case json(Data)
    case text(String)
    case empty
    case accepted(jobID: String)
}

public struct SupervisorAPIError: LocalizedError, Sendable {
    public let status: Int
    public let code: String
    public let message: String
    public let cliStatus: String?
    public let exitCode: Int?
    /// JSON-encoded error.details as supplied by the supervisor.
    public let details: Data?
    public var errorDescription: String? { message }
}

enum SupervisorProtocolError: String, LocalizedError {
    case unexpectedResponse = "Unexpected supervisor response."
    case invalidEvent = "Invalid supervisor event stream."
    case invalidLogSnapshot = "Invalid guest log snapshot."
    case invalidLogEvent = "Invalid guest log event."
    case streamClosed = "Supervisor event stream closed."

    var errorDescription: String? { rawValue }
}

public struct SupervisorJob: Sendable {
    public enum Status: String, Decodable, Sendable { case queued, running, succeeded, failed }

    public struct Progress: Decodable, Sendable {
        public let percent: Int
        public let label: String?
    }

    public let jobId: String
    public let status: Status
    public let kind: String?
    public let progress: Progress?
    public let log: [String]
    public let error: String?
    /// JSON-encoded command result, if the job published one.
    public let result: Data?
}

public struct SupervisorClient: Sendable {
    let transport: HTTPTransport

    public init(endpoint: SupervisorEndpoint) {
        transport = HTTPTransport(endpoint: endpoint)
    }

    /// Encode one raw identifier before joining it with route components.
    public static func segment(_ raw: String) -> String {
        let hex = Array("0123456789ABCDEF".utf8)
        var result: [UInt8] = []
        for byte in raw.utf8 {
            switch byte {
            case 65...90, 97...122, 48...57, 45, 46, 95, 126:
                result.append(byte)
            default:
                result.append(contentsOf: [37, hex[Int(byte >> 4)], hex[Int(byte & 15)]])
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    public func request(
        _ method: SupervisorMethod = .get, path: String, body: Data? = nil, contentType: String? = nil
    ) async throws -> SupervisorResponse {
        var retries = 0
        while true {
            do {
                return try await requestOnce(method, path: path, body: body, contentType: contentType)
            } catch {
                guard method == .get else { throw error }
                try await Self.waitToRetry(error, after: &retries)
            }
        }
    }

    func requestOnce(_ method: SupervisorMethod, path: String, body: Data? = nil,
                     contentType: String? = nil) async throws -> SupervisorResponse {
        try Task.checkCancellation()
        let response = try await transport.send(
            method: method.rawValue, path: path, body: body,
            contentType: contentType ?? (body == nil ? nil : "application/json")
        )
        try Task.checkCancellation()
        return try Self.interpret(response, doctorReport: method == .get && path == "/v1/doctor")
    }

    public func get<T: Decodable & Sendable>(_ path: String, as type: T.Type) async throws -> T {
        guard case let .json(body) = try await request(path: path) else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        return try JSONDecoder().decode(type, from: body)
    }

    public func version() async throws -> String {
        try await get("/v1/version", as: String.self)
    }

    public func job(_ id: String) async throws -> SupervisorJob {
        guard case let .json(body) = try await request(path: "/v1/jobs/\(Self.segment(id))"),
              let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              fields["jobId"] as? String == id,
              let raw = fields["status"] as? String, let status = SupervisorJob.Status(rawValue: raw) else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        return SupervisorJob(
            jobId: id, status: status, kind: fields["kind"] as? String,
            progress: try fields["progress"].map { try JSONDecoder().decode(SupervisorJob.Progress.self, from: Self.jsonData($0)) },
            log: fields["log"] as? [String] ?? [],
            error: fields["error"] as? String, result: try fields["result"].map(Self.jsonData)
        )
    }

    /// Retain the accepted ID in the caller so polling can resume after an interruption.
    public func waitForJob(_ id: String, pollInterval: Duration = .milliseconds(500)) async throws -> SupervisorJob {
        while true {
            let current = try await job(id)
            switch current.status {
            case .succeeded, .failed: return current
            case .queued, .running: try await Task.sleep(for: pollInterval)
            }
        }
    }

    private static func jsonData(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
    }

    private static func interpret(_ response: HTTPResponse, doctorReport: Bool) throws -> SupervisorResponse {
        let status = response.status
        let mime = response.contentType?.components(separatedBy: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isJSON = mime == "application/json" || mime?.hasSuffix("+json") == true
        let success = (200..<300).contains(status)
        var fields: [String: Any] = [:]
        if (isJSON || !success), !response.body.isEmpty {
            do {
                let value = try JSONSerialization.jsonObject(with: response.body, options: [.fragmentsAllowed])
                fields = value as? [String: Any] ?? [:]
            } catch where success {
                throw SupervisorProtocolError.unexpectedResponse
            } catch {
                // A failed request may have a plain-text error body.
            }
        }
        let exit = fields["exit_code"] as? Int
        let cliStatus = fields["status"] as? String
        // Failed checks are the result of a Doctor run. Preserve them for remediation.
        if doctorReport, success, isJSON, fields["command"] as? String == "doctor",
           fields["checks"] is [[String: Any]] { return .json(response.body) }
        if !success || cliStatus == "fail" || (exit ?? 0) != 0 {
            let error = fields["error"] as? [String: Any]
            let code = error?["code"] as? String ?? (success ? "cli_failed" : "http_\(status)")
            let auth = status == 401 || status == 403
            let message: String
            if auth {
                message = HTTPURLResponse.localizedString(forStatusCode: status)
            } else {
                let summary = fields["summary"] as? [String: Any]
                let fallback = isJSON || response.body.isEmpty
                    ? "Supervisor request failed (HTTP \(status))."
                    : String(decoding: response.body.prefix(1024), as: UTF8.self)
                let validation = (fields["errors"] as? [[String: Any]])?.first?["message"] as? String
                message = error?["message"] as? String ?? validation ?? summary?["message"] as? String
                    ?? fields["message"] as? String ?? fallback
            }
            throw SupervisorAPIError(
                status: status, code: code, message: message, cliStatus: cliStatus, exitCode: exit,
                details: auth ? nil : try error?["details"].map(jsonData)
            )
        }
        if status == 202 {
            guard let id = fields["jobId"] as? String, !id.isEmpty else {
                throw SupervisorProtocolError.unexpectedResponse
            }
            return .accepted(jobID: id)
        }
        if response.body.isEmpty { return .empty }
        if isJSON { return .json(response.body) }
        guard let text = String(data: response.body, encoding: .utf8) else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        return .text(text)
    }

    static func waitToRetry(_ error: any Error, after retries: inout Int) async throws {
        try Task.checkCancellation()
        guard retries < 2, isTransient(error) else { throw error }
        retries += 1
        try await Task.sleep(for: .milliseconds(100 * retries))
    }

    static func isTransient(_ error: any Error) -> Bool {
        let status: Int
        switch error {
        case let error as SupervisorAPIError: status = error.status
        case SupervisorTransportError.httpStatus(let value): status = value
        case SupervisorTransportError.slowConsumer: return true
        case let error as SupervisorTransportError: return error.retryableConnection
        case SupervisorProtocolError.streamClosed: return true
        default: return false
        }
        return [408, 429, 502, 503, 504].contains(status)
    }
}
