import Foundation
import VzDaemonKit

/// The CLI owns both the MCP LaunchAgent and its access tokens.
extension RestRouter {
    static let mcpScopes: Set<String> = ["read", "control", "admin"]

    /// Routes MCP status, the HTTP service switch and token management.
    func routeMCP(request: RestHTTPRequest, method: String, rest: [String]) throws -> RestHTTPResponse {
        switch (rest.dropFirst().first, rest.count, method) {
        case (nil, 1, "GET"):
            return try workerJSON(["mcp", "status", "--format", "json"])
        case ("service", 2, "PUT"):
            guard let body = try? bodyObject(request), body.count == 1,
                  case let .bool(enabled)? = body["enabled"] else {
                throw RestRouteError(400, .badRequest, "expected a single boolean enabled")
            }
            return try workerJSON(["services", enabled ? "start" : "stop", "mcp", "--format", "json"])
        case ("tokens", 2, "GET"):
            return try workerJSON(["mcp", "token", "list", "--format", "json"])
        case ("tokens", 2, "POST"):
            return try workerJSON(mcpCreateTokenArgs(try bodyObject(request)))
        case ("tokens", 3, "DELETE"):
            return try workerJSON(mcpRevokeTokenArgs(id: rest[2]))
        default:
            throw RestRouteError(404, .notFound, "mcp route")
        }
    }

    /// Maps `{"name", "scope"}` onto `mcp token create`. Names must not look like CLI flags.
    func mcpCreateTokenArgs(_ body: [String: JSONValue]) throws -> [String] {
        guard let name = optionalString(body["name"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, !name.hasPrefix("-") else {
            throw RestRouteError(400, .badRequest, "name required")
        }
        guard let scope = optionalString(body["scope"]), Self.mcpScopes.contains(scope) else {
            throw RestRouteError(400, .badRequest, "scope must be read, control or admin")
        }
        return ["mcp", "token", "create", "--name", name, "--scope", scope, "--format", "json"]
    }

    /// Maps a token ID onto `mcp token revoke`; IDs are `[a-z0-9_]{1,32}`.
    func mcpRevokeTokenArgs(id: String) throws -> [String] {
        guard Self.isMCPTokenID(id) else {
            throw RestRouteError(400, .badRequest, "invalid token id")
        }
        return ["mcp", "token", "revoke", id, "--format", "json"]
    }

    /// Checks bytes directly: a regex `$` would also accept a trailing newline.
    static func isMCPTokenID(_ id: String) -> Bool {
        (1...32).contains(id.utf8.count) && id.utf8.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || byte == UInt8(ascii: "_")
        }
    }
}
