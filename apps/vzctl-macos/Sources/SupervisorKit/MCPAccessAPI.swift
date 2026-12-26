import Foundation

/// Permission level of an MCP access token. Higher scopes include lower ones.
public enum MCPTokenScope: String, Codable, CaseIterable, Identifiable, Sendable {
    case read, control, admin
    public var id: String { rawValue }
}

/// `mcp` payload of `vzctl mcp status`.
public struct MCPStatus: Decodable, Equatable, Sendable {
    public struct Service: Decodable, Equatable, Sendable {
        public let label: String
        public let installed, loaded: Bool
    }
    public let url, listen, protocolVersion: String
    public let service: Service
    public let tokenCount: Int

    private enum CodingKeys: String, CodingKey {
        case url, listen, service
        case protocolVersion = "protocol_version", tokenCount = "token_count"
    }
}

/// One stored token as listed by the CLI. The secret is never part of it.
public struct MCPToken: Decodable, Equatable, Identifiable, Sendable {
    public let id, name: String
    public let scope: MCPTokenScope
    public let createdUnix: Int64
    public let stackID, project, stackPath: String?
    public let expiresUnix: Int64?
    public var created: Date { Date(timeIntervalSince1970: TimeInterval(createdUnix)) }
    public var expires: Date? { expiresUnix.map { Date(timeIntervalSince1970: TimeInterval($0)) } }

    private enum CodingKeys: String, CodingKey {
        case id, name, scope, createdUnix = "created_unix"
        case stackID = "stack_id", project, stackPath = "stack_path", expiresUnix = "expires_unix"
    }
}

/// A freshly created token. The CLI returns `secret` exactly once.
public struct MCPIssuedToken: Decodable, Identifiable, Sendable {
    public let token: MCPToken
    public let secret: String
    public var id: String { token.id }

    private enum CodingKeys: String, CodingKey { case secret }

    /// Decodes the flat CLI object: token fields plus `secret`.
    public init(from decoder: any Decoder) throws {
        token = try MCPToken(from: decoder)
        secret = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .secret)
    }
}

extension SupervisorClient {
    /// Endpoint, service state and token count of the local MCP server.
    public func mcpStatus() async throws -> MCPStatus {
        struct Envelope: Decodable { let mcp: MCPStatus }
        return try await get("/v1/mcp", as: Envelope.self).mcp
    }

    /// Switches only the HTTP LaunchAgent and reads back the observed state.
    public func setMCPEnabled(_ enabled: Bool) async throws -> MCPStatus {
        let body = try JSONEncoder().encode(["enabled": enabled])
        _ = try await request(.put, path: "/v1/mcp/service", body: body)
        return try await mcpStatus()
    }

    /// All stored MCP tokens, without secrets.
    public func mcpTokens() async throws -> [MCPToken] {
        struct Envelope: Decodable { let tokens: [MCPToken] }
        return try await get("/v1/mcp/tokens", as: Envelope.self).tokens
    }

    /// Creates a token and returns its one-time secret.
    public func createMCPToken(name: String, scope: MCPTokenScope) async throws -> MCPIssuedToken {
        struct Envelope: Decodable { let token: MCPIssuedToken }
        let body = try JSONEncoder().encode(["name": name, "scope": scope.rawValue])
        guard case let .json(data) = try await request(.post, path: "/v1/mcp/tokens", body: body) else {
            throw SupervisorProtocolError.unexpectedResponse
        }
        return try JSONDecoder().decode(Envelope.self, from: data).token
    }

    /// Revokes a token; clients using it lose access immediately.
    public func revokeMCPToken(id: String) async throws {
        _ = try await request(.delete, path: "/v1/mcp/tokens/" + Self.segment(id))
    }
}

/// Ready-to-paste client configurations for one token.
public struct MCPClientSnippets: Sendable {
    public let url, secret: String
    public init(url: String, secret: String) {
        self.url = url
        self.secret = secret
    }

    /// `claude mcp add` command for Claude Code.
    public var claudeCode: String {
        "claude mcp add --transport http vzctl \(url) --header \"Authorization: Bearer \(secret)\""
    }

    /// Generic `mcpServers` JSON entry for clients with a config file.
    public var json: String {
        let server: [String: Any] = ["type": "http", "url": url, "headers": ["Authorization": "Bearer " + secret]]
        let data = (try? JSONSerialization.data(withJSONObject: ["mcpServers": ["vzctl": server]],
                                                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
