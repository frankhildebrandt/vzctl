import Foundation
import Observation

/// Stable operation names are safe to export. They contain no request arguments.
public enum DiagnosticOperation: String, Sendable {
    case inventory, inspection, liveLogs, openProject, connection, doctor, debugDoctor, debugSources
    case postgresQuery, mysqlQuery, natsStreams, natsSubscribe, natsValue
    case installResolver, removeResolver, installBindHelper, initializeCA, trustCA, restartEdge
    case hostUplink, stackUplink, mcpAccess
}

public enum HostLinks {
    public static func webURL(_ text: String) throws -> URL {
        guard (text.hasPrefix("https://") || text.hasPrefix("http://")),
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let url = URL(string: text, encodingInvalidCharacters: false),
              let host = url.host, !host.isEmpty else { throw SettingsError.invalidURL }
        return url
    }
}

/// Store only known categories and numeric protocol metadata. Worker messages,
/// query rows, argv, HTTP bodies and YAML parser errors can contain arbitrary secrets.
public struct DiagnosticIssue: Equatable, Sendable {
    public let reason: String
    public let status: Int?
    public let exitCode: Int?

    public init(_ error: any Error) {
        let api = error as? SupervisorAPIError
        switch error {
        case SupervisorTransportError.httpStatus(let status): self.status = status
        default: status = api?.status
        }
        exitCode = api?.exitCode
        if let local = error as? SettingsError {
            reason = local.rawValue
        } else if let read = error as? ProjectReadError {
            reason = read == .invalidFolder ? "invalidFolder" : "ambiguousInventory"
        } else if let transport = error as? SupervisorTransportError {
            switch transport {
            case .invalidToken: reason = "invalidToken"
            case .invalidEndpoint: reason = "invalidEndpoint"
            case .connection: reason = "offline"
            case .httpStatus(404): reason = "not_found"
            case .httpStatus: reason = "requestFailed"
            case .invalidEventStream: reason = "invalidEventStream"
            default: reason = "invalidResponse"
            }
        } else if let api {
            let known = ["bad_request", "not_found", "conflict", "unauthorized", "forbidden",
                         "failed_precondition", "internal", "not_implemented", "cli_failed", "source_busy",
                         "source_dirty", "source_config_changed", "source_temporary_checkout", "source_untracked",
                         "source_worktree", "source_no_temporary_checkout", "source_detached_commits"]
            reason = known.contains(api.code) ? api.code : "requestFailed"
        } else if let protocolError = error as? SupervisorProtocolError {
            switch protocolError {
            case .unexpectedResponse: reason = "invalidResponse"
            case .invalidEvent: reason = "invalidEventStream"
            case .invalidLogSnapshot: reason = "invalidLogSnapshot"
            case .invalidLogEvent: reason = "invalidLogEvent"
            case .streamClosed: reason = "streamClosed"
            }
        } else if error is DecodingError {
            reason = "invalidResponse"
        } else if error is CocoaError || error is POSIXError {
            reason = "fileError"
        } else {
            reason = "requestFailed"
        }
    }

    public var metadata: String {
        [status.map { "HTTP \($0)" }, exitCode.map { "CLI \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }
}

public struct DiagnosticEntry: Identifiable, Sendable {
    public let id = UUID()
    public let date: Date
    public let operation: DiagnosticOperation
    public let issue: DiagnosticIssue

    public var report: String {
        [date.ISO8601Format(), operation.rawValue, issue.reason, issue.metadata]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

@Observable @MainActor public final class SessionDiagnostics {
    public private(set) var entries: [DiagnosticEntry] = []
    private var publisher: SessionErrorPublisher?
    public init() {}

    public func record(_ operation: DiagnosticOperation, _ issue: DiagnosticIssue) {
        entries.insert(DiagnosticEntry(date: .now, operation: operation, issue: issue), at: 0)
        if entries.count > 100 { entries.removeLast() }
    }

    public func clear() { entries.removeAll() }

    public var sharingWithMCP: Bool { publisher != nil }

    /// Share the same sanitized reports as “Copy diagnostics” for this app session only.
    public func shareWithMCP(_ enabled: Bool, state: URL? = nil) async throws {
        guard enabled else { publisher = nil; return }
        guard publisher == nil else { return }
        let root = state ?? URL(fileURLWithPath: SupervisorEndpoint.stateDirectory(ProcessInfo.processInfo.environment))
        let next = try SessionErrorPublisher(state: root)
        try await next.start { [weak self] in self?.entries.map(\.report) ?? [] }
        publisher = next
    }
}

public struct DoctorReport: Decodable, Sendable {
    public struct Check: Decodable, Sendable {
        public struct Details: Decodable, Sendable {
            public let socket: String?
            public let socket_connectable: Bool?
            public let guest_port: Int?
            public let cert, fingerprint: String?
            public let requires_helper: Bool?
            public let present: Bool?
            public let trusted: Bool?
            public let vz_edge_ok: Bool?
            public struct Remediation: Decodable, Sendable {
                public struct Edge: Decodable, Sendable { public let action: String? }
                public let edge: Edge?
            }
            public let remediation: Remediation?
        }
        public let id, status, message: String
        public let details: Details?
    }
    public struct Summary: Decodable, Sendable {
        public let ok, warnings, failures: Int
    }
    public let status: String
    public let summary: Summary
    public let checks: [Check]
    public var report: String { "doctor · ok=\(summary.ok) warnings=\(summary.warnings) failures=\(summary.failures)" }
}

public enum HostAction: Sendable {
    case installBindHelper, initializeCA, trustCA, restartEdge
    case resolver(install: Bool, projectFolder: URL)

    public var operation: DiagnosticOperation {
        switch self {
        case .installBindHelper: .installBindHelper
        case .initializeCA: .initializeCA
        case .trustCA: .trustCA
        case .restartEdge: .restartEdge
        case .resolver(let install, _): install ? .installResolver : .removeResolver
        }
    }
}

extension SupervisorClient {
    public func doctor() async throws -> DoctorReport {
        guard case let .json(data) = try await request(path: "/v1/doctor") else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        return try JSONDecoder().decode(DoctorReport.self, from: data)
    }

    public func perform(_ action: HostAction) async throws {
        let path: String
        var method: SupervisorMethod = .post
        var body: Data?
        switch action {
        case .installBindHelper: path = "/v1/dns/bind-helper"
        case .initializeCA: path = "/v1/certs/ca/init"
        case .trustCA: path = "/v1/certs/ca/install"
        case .restartEdge: path = "/v1/services/edge/restart"
        case .resolver(let install, let folder):
            guard folder.isFileURL, folder.path.hasPrefix("/") else { throw SettingsError.invalidPath }
            path = "/v1/dns/resolver"
            method = install ? .post : .delete
            body = try JSONEncoder().encode(["config": folder.appendingPathComponent("hypernetwork.config.yaml").path])
        }
        do {
            _ = try await request(method, path: path, body: body)
        } catch let error as SupervisorAPIError where path.hasPrefix("/v1/dns/") {
            let msg = error.message.lowercased()
            if ["(-128)", "cancelled", "canceled", "abgebrochen"].contains(where: msg.contains) {
                throw SettingsError.adminCancelled
            }
            throw error
        }
    }
}

public enum DebugKind: String, CaseIterable, Sendable { case postgres, mysql, nats }

public struct DebugSource: Decodable, Equatable, Sendable {
    public let `default`, via: String
    public let entries: [String]
}

public struct DebugHealth: Decodable, Sendable {
    public struct Check: Decodable, Sendable {
        public let type, status: String
        public let tool, via, vmId, message: String?
    }
    public let ok: Bool
    public let checks: [Check]
}

public enum DebugQuery: Sendable {
    case postgres(String), mysql(String), streams, subscribe(String), value(bucket: String, key: String)
    public var operation: DiagnosticOperation {
        switch self {
        case .postgres: .postgresQuery
        case .mysql: .mysqlQuery
        case .streams: .natsStreams
        case .subscribe: .natsSubscribe
        case .value: .natsValue
        }
    }
}

public struct DebugResult: Sendable {
    public let display: String
    /// The clipboard contains execution metadata only. Arbitrary SQL/NATS data stays in the view.
    public let report: String
}

extension SupervisorClient {
    private func debugPath(_ id: String, _ path: String) -> String {
        "/v1/stacks/\(Self.segment(id))/debug/" + path
    }

    public func debugSources(_ id: String) async throws -> [String: DebugSource] {
        struct Envelope: Decodable { struct Sources: Decodable { let dataSources: [String: DebugSource] }
            let sources: Sources }
        return try await get(debugPath(id, "sources"), as: Envelope.self).sources.dataSources
    }

    public func debugHealth(_ id: String) async throws -> DebugHealth {
        struct Envelope: Decodable { let doctor: DebugHealth }
        return try await get(debugPath(id, "doctor"), as: Envelope.self).doctor
    }

    public func query(_ query: DebugQuery, stack: String, source: String) async throws -> DebugResult {
        var path: String
        var method: SupervisorMethod = .post
        var params: [String: Any] = ["source": source]
        switch query {
        case .mysql(let sql), .postgres(let sql):
            path = query.operation == .mysqlQuery ? "mysql/query" : "postgres/query"
            params["sql"] = sql
            params["maxRows"] = 100
            params["timeoutMs"] = 30000
        case .streams:
            method = .get
            path = "nats/streams?source=" + Self.segment(source)
        case .subscribe(let subject):
            path = "nats/sub"
            params["subject"] = subject
            params["count"] = 10
            params["timeoutMs"] = 15000
        case .value(let bucket, let key):
            path = "nats/kv/get"
            params["bucket"] = bucket
            params["key"] = key
        }
        let body = method == .get ? nil : try JSONSerialization.data(withJSONObject: params)
        guard case let .json(data) = try await request(method, path: debugPath(stack, path), body: body),
              let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        let resultKey: String
        switch query {
        case .postgres, .mysql: resultKey = "result"
        case .streams: resultKey = "streams"
        case .subscribe: resultKey = "messages"
        case .value: resultKey = "value"
        }
        guard let result = fields[resultKey] else { throw SupervisorProtocolError.unexpectedResponse }
        let formatted = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed])
        let count = (fields["result"] as? [String: Any])?["rowCount"] as? Int
        let report = query.operation.rawValue + " · OK" + (count.map { " · rows=\($0)" } ?? "")
        return DebugResult(display: String(decoding: formatted, as: UTF8.self), report: report)
    }
}
