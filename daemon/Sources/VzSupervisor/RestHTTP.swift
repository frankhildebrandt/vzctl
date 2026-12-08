import Foundation
import VzDaemonKit

struct RestErrorBody: Codable, Sendable {
    struct ErrorPayload: Codable, Sendable {
        var code: String
        var message: String
        var details: [String: JSONValue]?
    }

    var error: ErrorPayload
}

enum RestErrorCode: String, Sendable {
    case badRequest = "bad_request"
    case notFound = "not_found"
    case conflict = "conflict"
    case unauthorized = "unauthorized"
    case forbidden = "forbidden"
    case failedPrecondition = "failed_precondition"
    case sourceBusy = "source_busy"
    case sourceDirty = "source_dirty"
    case sourceConfigChanged = "source_config_changed"
    case sourceUntracked = "source_untracked"
    case sourceWorktree = "source_worktree"
    case sourceNoTemporaryCheckout = "source_no_temporary_checkout"
    case sourceTemporaryCheckout = "source_temporary_checkout"
    case sourceDetachedCommits = "source_detached_commits"
    case internalError = "internal"
    case notImplemented = "not_implemented"
}

struct RestHTTPRequest: Sendable {
    var method: String
    var path: String
    var query: [String: String]
    var headers: [String: String]
    var body: Data
}

struct RestHTTPResponse: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data

    static func json(
        _ status: Int,
        _ value: some Encodable,
        headers: [String: String] = [:]
    ) throws -> RestHTTPResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var merged = headers
        merged["Content-Type"] = "application/json; charset=utf-8"
        return RestHTTPResponse(status: status, headers: merged, body: try encoder.encode(value))
    }

    static func jsonValue(
        _ status: Int,
        _ value: JSONValue,
        headers: [String: String] = [:]
    ) throws -> RestHTTPResponse {
        try json(status, value, headers: headers)
    }

    static func text(
        _ status: Int,
        _ text: String,
        contentType: String = "text/plain; charset=utf-8"
    ) -> RestHTTPResponse {
        RestHTTPResponse(
            status: status,
            headers: ["Content-Type": contentType],
            body: Data(text.utf8)
        )
    }

    static func error(
        _ status: Int,
        code: RestErrorCode,
        message: String,
        details: [String: JSONValue]? = nil
    ) throws -> RestHTTPResponse {
        try json(
            status,
            RestErrorBody(error: .init(code: code.rawValue, message: message, details: details))
        )
    }

    static func empty(_ status: Int) -> RestHTTPResponse {
        RestHTTPResponse(status: status, headers: [:], body: Data())
    }
}

enum RestHTTP {
    static let statusText: [Int: String] = [
        200: "OK",
        201: "Created",
        202: "Accepted",
        204: "No Content",
        400: "Bad Request",
        401: "Unauthorized",
        403: "Forbidden",
        404: "Not Found",
        408: "Request Timeout",
        409: "Conflict",
        413: "Content Too Large",
        429: "Too Many Requests",
        431: "Request Header Fields Too Large",
        500: "Internal Server Error",
        501: "Not Implemented",
        503: "Service Unavailable",
    ]

    static let maxHeaderBytes = 64 * 1024
    static let maxBodyBytes = 8 * 1024 * 1024

    enum ParseResult: Sendable {
        /// More bytes are needed.
        case incomplete
        /// Malformed or over-limit request; answer with `status` and close.
        case invalid(status: Int, message: String)
        case complete(RestHTTPRequest)
    }

    /// Convenience for complete buffers (tests, one-shot parsing).
    static func parseRequest(from data: Data) -> RestHTTPRequest? {
        if case let .complete(request) = parse(data) { return request }
        return nil
    }

    static func parse(
        _ data: Data,
        maxHeaderBytes: Int = maxHeaderBytes,
        maxBodyBytes: Int = maxBodyBytes
    ) -> ParseResult {
        var reader = RestHTTPRequestReader(maxHeaderBytes: maxHeaderBytes, maxBodyBytes: maxBodyBytes)
        reader.append(data)
        return reader.next()
    }

    /// Parses the header block (without the terminating CRLFCRLF).
    /// Returns the request without body plus the declared body length.
    static func parseHead(_ headerData: Data, maxBodyBytes: Int) -> Result<(RestHTTPRequest, Int), RestHTTPParseError> {
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .failure(.init(400, "request head is not UTF-8"))
        }
        let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let requestLine = lines.first else { return .failure(.init(400, "missing request line")) }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty,
              parts[2].hasPrefix("HTTP/1."),
              parts[0].allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "-") })
        else {
            return .failure(.init(400, "malformed request line"))
        }
        let method = String(parts[0])
        let rawTarget = String(parts[1])
        guard rawTarget.hasPrefix("/") else { return .failure(.init(400, "request target must be origin-form")) }
        let (path, query) = splitTarget(rawTarget)

        var headers: [String: String] = [:]
        var contentLengths: Set<String> = []
        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            guard let colon = line.firstIndex(of: ":") else {
                return .failure(.init(400, "malformed header line"))
            }
            let name = String(line[..<colon]).lowercased()
            guard !name.isEmpty, !name.contains(where: { $0 == " " || $0 == "\t" }) else {
                return .failure(.init(400, "malformed header name"))
            }
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if name == "content-length" { contentLengths.insert(value) }
            if let existing = headers[name], name != "content-length" {
                headers[name] = existing + ", " + value
            } else {
                headers[name] = value
            }
        }
        if headers["transfer-encoding"] != nil {
            // Chunked bodies are not supported; refusing avoids request smuggling.
            return .failure(.init(501, "Transfer-Encoding is not supported; send Content-Length"))
        }
        var length = 0
        if !contentLengths.isEmpty {
            guard contentLengths.count == 1, let text = contentLengths.first,
                  !text.isEmpty, text.allSatisfy(\.isASCII), text.allSatisfy(\.isNumber),
                  text.count <= 19, let parsed = Int(text), parsed >= 0
            else {
                return .failure(.init(400, "invalid Content-Length"))
            }
            guard parsed <= maxBodyBytes else {
                return .failure(.init(413, "request body exceeds \(maxBodyBytes) bytes"))
            }
            length = parsed
        }
        return .success((
            RestHTTPRequest(method: method.uppercased(), path: path, query: query, headers: headers, body: Data()),
            length
        ))
    }

    static func encodeResponse(_ response: RestHTTPResponse) -> Data {
        let reason = statusText[response.status] ?? "Status"
        var headerLines = [
            "HTTP/1.1 \(response.status) \(reason)",
            "Content-Length: \(response.body.count)",
            "Connection: close",
        ]
        for (key, value) in response.headers.sorted(by: { $0.key < $1.key }) {
            if key.lowercased() == "content-length" || key.lowercased() == "connection" {
                continue
            }
            headerLines.append("\(key): \(value)")
        }
        var data = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        data.append(response.body)
        return data
    }

    private static func splitTarget(_ target: String) -> (String, [String: String]) {
        // Keep the path percent-encoded so `%2F` in resource IDs (e.g. `project%2Fvm`)
        // survives until `pathSegments` splits and decodes each segment.
        guard let q = target.firstIndex(of: "?") else {
            return (target, [:])
        }
        let path = String(target[..<q])
        let queryString = String(target[target.index(after: q)...])
        var query: [String: String] = [:]
        for pair in queryString.split(separator: "&") {
            let pieces = pair.split(separator: "=", maxSplits: 1)
            let key = percentDecode(String(pieces[0]))
            let value = pieces.count > 1 ? percentDecode(String(pieces[1])) : ""
            query[key] = value
        }
        return (path, query)
    }

    static func percentDecode(_ value: String) -> String {
        var result = ""
        var i = value.startIndex
        while i < value.endIndex {
            let ch = value[i]
            if ch == "%",
               value.index(i, offsetBy: 2, limitedBy: value.endIndex) != nil
            {
                let hex = value[value.index(after: i) ... value.index(i, offsetBy: 2)]
                if let byte = UInt8(hex, radix: 16) {
                    result.append(Character(UnicodeScalar(byte)))
                    i = value.index(i, offsetBy: 3)
                    continue
                }
            }
            if ch == "+" {
                result.append(" ")
            } else {
                result.append(ch)
            }
            i = value.index(after: i)
        }
        return result
    }

    static func pathSegments(_ path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true)
            .map { percentDecode(String($0)) }
    }
}

struct RestHTTPParseError: Error, Equatable, Sendable {
    var status: Int
    var message: String

    init(_ status: Int, _ message: String) {
        self.status = status
        self.message = message
    }
}

/// Incremental HTTP/1.1 request reader: scans for the header terminator once
/// (resuming where the previous scan stopped) and then only counts body bytes.
struct RestHTTPRequestReader: Sendable {
    private let maxHeaderBytes: Int
    private let maxBodyBytes: Int
    private var buffer = Data()
    private var scanned = 0
    private var head: (request: RestHTTPRequest, bodyStart: Int, length: Int)?

    init(maxHeaderBytes: Int = RestHTTP.maxHeaderBytes, maxBodyBytes: Int = RestHTTP.maxBodyBytes) {
        self.maxHeaderBytes = maxHeaderBytes
        self.maxBodyBytes = maxBodyBytes
    }

    var bufferedBytes: Int { buffer.count }

    mutating func append(_ data: Data) {
        buffer.append(data)
    }

    mutating func append(_ bytes: UnsafeRawBufferPointer) {
        buffer.append(contentsOf: bytes)
    }

    mutating func next() -> RestHTTP.ParseResult {
        if head == nil {
            guard let end = findHeaderEnd() else {
                if buffer.count > maxHeaderBytes {
                    return .invalid(status: 431, message: "request head exceeds \(maxHeaderBytes) bytes")
                }
                return .incomplete
            }
            guard end <= maxHeaderBytes else {
                return .invalid(status: 431, message: "request head exceeds \(maxHeaderBytes) bytes")
            }
            switch RestHTTP.parseHead(Data(buffer.prefix(end)), maxBodyBytes: maxBodyBytes) {
            case let .failure(error):
                return .invalid(status: error.status, message: error.message)
            case let .success((request, length)):
                head = (request, end + 4, length)
            }
        }
        guard let head else { return .incomplete }
        let available = buffer.count - head.bodyStart
        guard available >= head.length else { return .incomplete }
        var request = head.request
        let start = buffer.startIndex + head.bodyStart
        request.body = Data(buffer[start..<(start + head.length)])
        return .complete(request)
    }

    private mutating func findHeaderEnd() -> Int? {
        let count = buffer.count
        guard count >= 4 else { return nil }
        // Resume 3 bytes back so a terminator split across reads is still found.
        var i = max(0, scanned - 3)
        let base = buffer.startIndex
        while i <= count - 4 {
            if buffer[base + i] == 0x0D, buffer[base + i + 1] == 0x0A,
               buffer[base + i + 2] == 0x0D, buffer[base + i + 3] == 0x0A
            {
                return i
            }
            i += 1
        }
        scanned = count
        return nil
    }
}
