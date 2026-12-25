import CryptoKit
import Darwin
import Foundation
import VzDaemonKit

struct StackRegistryRecord: Sendable {
    var id: String
    var path: String
    var name: String
    var openedAt: String

    var json: JSONValue {
        .object([
            "id": .string(id),
            "path": .string(path),
            "name": .string(name),
            "openedAt": .string(openedAt),
        ])
    }
}

enum RestStackStore {
    static func configURL(for path: String) -> URL {
        URL(fileURLWithPath: path).appendingPathComponent("hypernetwork.config.yaml")
    }

    static func diagramURL(for path: String) -> URL {
        URL(fileURLWithPath: path)
            .appendingPathComponent(".vzctl", isDirectory: true)
            .appendingPathComponent("diagram.json")
    }

    static func readDocument(at url: URL, contentType: String) throws -> RestHTTPResponse {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            throw StackStoreError.notFound(url.path)
        }
        guard String(data: data, encoding: .utf8) != nil else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return RestHTTPResponse(status: 200, headers: [
            "Content-Type": contentType + "; charset=utf-8", "ETag": "\"\(revision(data))\""
        ], body: data)
    }

    static func revision(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The CLI's config writer takes flock on .<resolved filename>.lock too.
    /// Keep the lock inode across atomic replacements and across processes.
    private static func withFileLock<T>(at url: URL, perform: (URL) throws -> T) throws -> T {
        let target = url.resolvingSymlinksInPath()
        let dir = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lock = dir.appendingPathComponent("." + target.lastPathComponent + ".lock")
        let fd = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let deadline = ContinuousClock.now + .seconds(10)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard ContinuousClock.now < deadline else {
                throw RestRouteError(503, .failedPrecondition, "File is locked by another writer: " + url.lastPathComponent)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return try perform(target)
    }

    static func writeDocument(_ data: Data, at url: URL, expected: String? = nil) throws {
        try withFileLock(at: url) { target in
            if let expected {
                let current: Data?
                do { current = try Data(contentsOf: target) }
                catch let error as CocoaError where error.code == .fileReadNoSuchFile { current = nil }
                // A lost acknowledgment can be retried without replacing the file again.
                if current == data { return }
                guard expected == (current.map(revision) ?? "missing") else {
                    throw RestRouteError(409, .conflict, "File changed since loading: " + url.lastPathComponent)
                }
            }
            try data.write(to: target, options: .atomic)
        }
    }

    static func createScaffold(_ yaml: String, at url: URL) throws {
        // Registering an existing project also works in a read-only directory.
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try withFileLock(at: url) { target in
            if !FileManager.default.fileExists(atPath: target.path) {
                try Data(yaml.utf8).write(to: target, options: .atomic)
            }
        }
    }

    /// The directory name, or with a suffix of the path when another stack has it.
    static func freeStackID(for path: String, taken: Set<String>) -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        guard !name.isEmpty, name != "/" else { return UUID().uuidString.lowercased() }
        return taken.contains(name) ? name + "-" + revision(Data(path.utf8)).prefix(12) : name
    }

    /// Resolves links and the stored case of `path`; a missing path stays as it is.
    static func canonicalPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

enum StackStoreError: Error, CustomStringConvertible {
    case notFound(String)

    var description: String {
        switch self {
        case let .notFound(path):
            return "not found: \(path)"
        }
    }
}
