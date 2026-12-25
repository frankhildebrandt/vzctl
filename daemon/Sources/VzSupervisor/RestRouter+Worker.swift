import Darwin
import Foundation
import VzDaemonKit

/// Shared route helpers: supervisor RPC calls, `vzctl` worker/CLI invocation
/// (incl. elevated runs) and request-body parsing.
extension RestRouter {
    // MARK: - Helpers

    func rpcOK(_ method: String, params: JSONValue? = nil) throws -> RestHTTPResponse {
        let result = try rpcResult(method, params: params)
        return try RestHTTPResponse.jsonValue(200, result)
    }

    func rpcResult(_ method: String, params: JSONValue? = nil) throws -> JSONValue {
        guard let server else {
            throw RestRouteError(500, .internalError, "supervisor not ready")
        }
        let response = server.dispatchRPC(method: method, params: params)
        if let error = response.error {
            throw RestRouteError(400, .failedPrecondition, error.message)
        }
        return response.result ?? .null
    }

    func workerJSON(_ args: [String], stdin: Data? = nil) throws -> RestHTTPResponse {
        let value = try workerResult(args, stdin: stdin)
        return try RestHTTPResponse.jsonValue(200, value)
    }

    /// DNS resolver / bind-helper writes need root; retry via macOS Admin dialog.
    func workerJSONPrivileged(_ args: [String]) throws -> RestHTTPResponse {
        let value = try workerResult(args)
        if !dnsEnvelopeNeedsElevation(value) {
            return try RestHTTPResponse.jsonValue(200, value)
        }
        let elevated = try runElevatedVzctl(args)
        return try RestHTTPResponse.jsonValue(200, elevated)
    }

    func dnsEnvelopeNeedsElevation(_ value: JSONValue) -> Bool {
        guard case let .object(obj) = value else { return false }
        if case let .string(status)? = obj["status"], status == "ok" {
            return false
        }
        if case let .number(code)? = obj["exit_code"], code == 19 {
            return true
        }
        let message: String = {
            if case let .object(summary)? = obj["summary"],
               case let .string(text)? = summary["message"]
            {
                return text
            }
            if case let .string(text)? = obj["message"] { return text }
            return String(describing: value)
        }()
        return message.contains("Permission denied")
            || message.contains("run this command with sudo")
            || message.contains("os error 13")
            || message.contains("launchctl bootstrap failed")
            || message.contains("/Library/LaunchDaemons")
    }

    func runElevatedVzctl(_ args: [String]) throws -> JSONValue {
        let vzctl = try resolveVzctlPath()
        let shell = ([vzctl] + args).map(shellQuote).joined(separator: " ")
        let escaped = shell
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        process.waitUntilExit()
        let stdout = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw RestRouteError(
                500,
                .internalError,
                detail.isEmpty
                    ? "Admin elevation failed or cancelled for: \(args.joined(separator: " "))"
                    : detail
            )
        }
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
           let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        {
            return value
        }
        // osascript may wrap output; recover JSON object if present.
        if let start = trimmed.firstIndex(of: "{"),
           let end = trimmed.lastIndex(of: "}"),
           start < end
        {
            let slice = String(trimmed[start ... end])
            if let data = slice.data(using: .utf8),
               let value = try? JSONDecoder().decode(JSONValue.self, from: data)
            {
                return value
            }
        }
        return .object([
            "apiVersion": .string("vzctl.dev/v1"),
            "status": .string("ok"),
            "exit_code": .number(0),
            "summary": .object(["message": .string(trimmed.isEmpty ? "elevated ok" : trimmed)]),
        ])
    }

    func resolveVzctlPath() throws -> String {
        if let env = ProcessInfo.processInfo.environment["VZCTL_BIN"],
           FileManager.default.isExecutableFile(atPath: env)
        {
            return env
        }
        let sibling = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent()
            .appendingPathComponent("vzctl")
            .path
        if FileManager.default.isExecutableFile(atPath: sibling) {
            return sibling
        }
        for dir in ["/Users/\(NSUserName())/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"] {
            let candidate = "\(dir)/vzctl"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        throw RestRouteError(500, .internalError, "vzctl binary not found (set VZCTL_BIN)")
    }

    func shellQuote(_ value: String) -> String {
        if value.isEmpty { return "''" }
        if value.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "/._-:@+=".contains(Character($0)) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func workerResult(_ args: [String], stdin: Data? = nil) throws -> JSONValue {
        let result = try jobs.runSync(arguments: args, stdin: stdin)
        let trimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
           let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        {
            return value
        }
        if result.exitCode != 0 {
            throw RestRouteError(
                500,
                .internalError,
                result.stderr.isEmpty ? "vzctl failed (\(result.exitCode))" : result.stderr
            )
        }
        return .object(["stdout": .string(result.stdout)])
    }

    func bodyObject(_ request: RestHTTPRequest) throws -> [String: JSONValue] {
        if request.body.isEmpty { return [:] }
        let value = try JSONDecoder().decode(JSONValue.self, from: request.body)
        guard case let .object(obj) = value else {
            throw RestRouteError(400, .badRequest, "JSON object required")
        }
        return obj
    }

    func bodyText(_ request: RestHTTPRequest) throws -> String {
        if let obj = try? bodyObject(request), case let .string(content)? = obj["content"] {
            return content
        }
        guard let text = String(data: request.body, encoding: .utf8) else {
            throw RestRouteError(400, .badRequest, "UTF-8 body required")
        }
        return text
    }

    func optionalBool(_ value: JSONValue?) -> Bool? {
        guard let value else { return nil }
        if case let .bool(b) = value { return b }
        return nil
    }

    func optionalString(_ value: JSONValue?) -> String? {
        guard case let .string(raw)? = value, !raw.isEmpty else { return nil }
        return raw
    }

    func optionalInt(_ value: JSONValue?) -> Int? {
        value?.intValue ?? value?.stringValue.flatMap { Int($0) }
    }

    /// An optional whole number of a request body; other numbers are a 400.
    func wholeNumber(_ key: String, in body: [String: JSONValue]) throws -> Int? {
        guard case let .number(raw)? = body[key] else { return nil }
        guard let value = Int(exactly: raw) else {
            throw RestRouteError(400, .badRequest, "\(key) must be a whole number")
        }
        return value
    }
}
