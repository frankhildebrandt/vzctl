import Darwin
import Foundation
import VzDaemonKit

enum RestListenSpec: Equatable, Sendable {
    case unix(path: String)
    case tcp(host: String, port: UInt16)

    var description: String {
        switch self {
        case let .unix(path):
            return "unix:\(path)"
        case let .tcp(host, port):
            return "tcp:\(host):\(port)"
        }
    }

    static func parse(_ raw: String) throws -> RestListenSpec {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("unix:") {
            let path = String(trimmed.dropFirst("unix:".count))
            guard !path.isEmpty else {
                throw RestConfigError.invalidListen("unix path is empty")
            }
            return .unix(path: path)
        }
        if trimmed.hasPrefix("tcp:") {
            let rest = String(trimmed.dropFirst("tcp:".count))
            guard let colon = rest.lastIndex(of: ":") else {
                throw RestConfigError.invalidListen("tcp listen requires host:port")
            }
            let host = String(rest[..<colon])
            let portText = String(rest[rest.index(after: colon)...])
            guard !host.isEmpty, let port = UInt16(portText), port > 0 else {
                throw RestConfigError.invalidListen("invalid tcp host/port")
            }
            // v1: loopback only
            let allowed = host == "127.0.0.1" || host == "localhost" || host == "::1"
            guard allowed else {
                throw RestConfigError.invalidListen("tcp listen must be loopback (127.0.0.1 / ::1)")
            }
            return .tcp(host: host == "localhost" ? "127.0.0.1" : host, port: port)
        }
        throw RestConfigError.invalidListen(
            "listen must be unix:<path> or tcp:<host>:<port>, got \(trimmed)"
        )
    }
}

enum RestConfigError: Error, CustomStringConvertible, Equatable {
    case invalidListen(String)

    var description: String {
        switch self {
        case let .invalidListen(message):
            return message
        }
    }
}

enum RestConfig {
    static func resolve(
        stateDirectory: URL,
        flagValue: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> RestListenSpec {
        if let flagValue, !flagValue.isEmpty {
            return try RestListenSpec.parse(flagValue)
        }
        if let env = environment["VZCTL_API_LISTEN"], !env.isEmpty {
            return try RestListenSpec.parse(env)
        }
        let path = stateDirectory.appendingPathComponent("api.sock").path
        return .unix(path: path)
    }

    /// Parse `serve` argv for `--api-listen <spec>` (consumes flag + value).
    static func parseServeArgs(_ args: [String]) throws -> (apiListen: String?, remaining: [String]) {
        var apiListen: String?
        var remaining: [String] = []
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--api-listen" {
                i += 1
                guard i < args.count else {
                    throw RestConfigError.invalidListen("--api-listen requires a value")
                }
                apiListen = args[i]
            } else if arg.hasPrefix("--api-listen=") {
                apiListen = String(arg.dropFirst("--api-listen=".count))
            } else {
                remaining.append(arg)
            }
            i += 1
        }
        return (apiListen, remaining)
    }
}

/// TCP REST mode (`tcp:127.0.0.1:<port>`) has no peer credentials, so every request
/// must present `Authorization: Bearer <token>` from a 0600 token file, address the
/// listener via a loopback `Host` and carry no `Origin` (browser/DNS-rebinding guard).
/// UDS mode keeps peer-UID authentication and is unaffected.
struct RestTCPAuth: Sendable {
    struct Rejection: Equatable, Sendable {
        var status: Int
        var message: String
    }

    let token: String
    let tokenPath: String
    let port: UInt16

    static func defaultTokenURL(stateDirectory: URL) -> URL {
        stateDirectory.appendingPathComponent("api.token")
    }

    /// Loads the token, creating (or replacing an unsafe) file with mode 0600.
    static func load(tokenURL: URL, port: UInt16) throws -> RestTCPAuth {
        let path = tokenURL.path
        if let existing = try? readSafeToken(path: path) {
            return RestTCPAuth(token: existing, tokenPath: path, port: port)
        }
        let token = generateToken()
        try FileManager.default.createDirectory(
            at: tokenURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let temporary = path + ".tmp-\(getpid())"
        Darwin.unlink(temporary)
        let fd = Darwin.open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw SupervisorError.system("create api token", errno) }
        let written = SocketIO.writeAll(Data((token + "\n").utf8), to: fd)
        Darwin.fsync(fd)
        Darwin.close(fd)
        guard written, Darwin.rename(temporary, path) == 0 else {
            let code = errno
            Darwin.unlink(temporary)
            throw SupervisorError.system("write api token", code)
        }
        return RestTCPAuth(token: token, tokenPath: path, port: port)
    }

    /// Token from an existing regular file owned by us with mode 0600; nil otherwise.
    static func readSafeToken(path: String) throws -> String? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0
        else { return nil }
        let text = try String(contentsOfFile: path, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count >= 32 ? text : nil
    }

    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        arc4random_buf(&bytes, bytes.count)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    func check(_ request: RestHTTPRequest) -> Rejection? {
        if request.headers["origin"] != nil {
            return Rejection(status: 403, message: "cross-origin requests are not allowed")
        }
        guard let host = request.headers["host"], Self.isLoopbackHost(host, port: port) else {
            return Rejection(status: 403, message: "Host must address the loopback listener")
        }
        guard let authorization = request.headers["authorization"] else {
            return Rejection(status: 401, message: "missing bearer token (see \(tokenPath))")
        }
        let prefix = "bearer "
        guard authorization.count > prefix.count,
              authorization.lowercased().hasPrefix(prefix)
        else {
            return Rejection(status: 401, message: "invalid authorization scheme")
        }
        let presented = String(authorization.dropFirst(prefix.count))
            .trimmingCharacters(in: .whitespaces)
        guard Self.constantTimeEqual(presented, token) else {
            return Rejection(status: 401, message: "invalid bearer token")
        }
        return nil
    }

    /// `127.0.0.1`, `localhost` or `[::1]`, optionally with the listener port.
    static func isLoopbackHost(_ raw: String, port: UInt16) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespaces).lowercased()
        let host: Substring
        var portText: Substring?
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]") else { return false }
            host = value[value.index(after: value.startIndex)..<close]
            let rest = value[value.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return false }
                portText = rest.dropFirst()
            }
        } else if let colon = value.lastIndex(of: ":") {
            host = value[..<colon]
            portText = value[value.index(after: colon)...]
        } else {
            host = Substring(value)
        }
        guard ["127.0.0.1", "localhost", "::1"].contains(String(host)) else { return false }
        if let portText {
            guard let parsed = UInt16(portText), parsed == port else { return false }
        }
        return true
    }

    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        var difference = UInt8(a.count == b.count ? 0 : 1)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            difference |= x ^ y
        }
        return difference == 0
    }
}
