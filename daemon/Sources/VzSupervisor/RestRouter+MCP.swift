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
        case ("tokens", 2, "POST"),
             ("tokens", 3, "POST") where rest[2] == "restricted":
            guard let body = try? bodyObject(request) else {
                throw RestRouteError(400, .badRequest, "JSON object required")
            }
            // Older supervisors silently ignore new fields on /tokens. Clients
            // can require support by using /restricted without any fallback.
            if rest.count == 3 && body["stackId"] == nil && body["ttlSeconds"] == nil {
                throw RestRouteError(400, .badRequest, "stackId or ttlSeconds required")
            }
            return try workerJSON(mcpCreateTokenArgs(body))
        case ("tokens", 3, "DELETE"):
            return try workerJSON(mcpRevokeTokenArgs(id: rest[2]))
        default:
            throw RestRouteError(404, .notFound, "mcp route")
        }
    }

    /// Never let a malformed or misspelled restriction become an unrestricted token.
    func mcpCreateTokenArgs(_ body: [String: JSONValue]) throws -> [String] {
        guard Set(body.keys).isSubset(of: ["name", "scope", "stackId", "ttlSeconds"]) else {
            throw RestRouteError(400, .badRequest, "expected name, scope, stackId or ttlSeconds")
        }
        guard let name = optionalString(body["name"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, !name.hasPrefix("-"), !name.contains("\0") else {
            throw RestRouteError(400, .badRequest, "name required")
        }
        guard let scope = optionalString(body["scope"]), Self.mcpScopes.contains(scope) else {
            throw RestRouteError(400, .badRequest, "scope must be read, control or admin")
        }
        var args = ["mcp", "token", "create", "--name", name, "--scope", scope]
        if let value = body["stackId"] {
            guard scope == "read", case let .string(id) = value, !id.hasPrefix("-"),
                  !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw RestRouteError(400, .badRequest, "stackId requires a registry ID and scope read")
            }
            args += ["--stack-id", id]
        }
        if let value = body["ttlSeconds"] {
            guard scope == "read", case let .number(raw) = value,
                  let seconds = UInt32(exactly: raw), seconds > 0 else {
                throw RestRouteError(400, .badRequest, "ttlSeconds requires an integer in 1...4294967295 and scope read")
            }
            args += ["--ttl-seconds", String(seconds)]
        }
        return args + ["--format", "json"]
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
