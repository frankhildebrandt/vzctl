import CryptoKit
import Darwin
import Foundation

/// Immutable configs keep the child identity stable across reconcile generations,
/// while changed contents still produce new arguments and restart the child.
enum EdgeServiceConfiguration {
    static func write(
        _ value: String, directory: URL, prefix: String, suffix: String = ""
    ) throws -> String {
        let bytes = Data(value.utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = chmod(directory.path, 0o700)
        let target = directory.appendingPathComponent("\(prefix).\(digest)\(suffix)")
        if (try? Data(contentsOf: target)) != bytes {
            try bytes.write(to: target, options: .atomic)
        }
        _ = chmod(target.path, 0o600)
        return target.path
    }

    /// Deletes configs named by `write`, or by a generation number in older versions,
    /// from `root` and its project folders unless their path is in `active`.
    /// `limit` keeps one pass short enough for callers that wait for vz-edge.
    static func prune(root: URL, prefix: String, active: Set<String>, limit: Int = 1_000) {
        let configs = ([root] + folders(in: root)).flatMap { directory in
            names(in: directory)
                .filter { isConfigName($0, prefix: prefix) }
                .map { directory.appendingPathComponent($0).path }
        }
        let stale = configs.filter { !active.contains($0) }
        for path in stale.prefix(limit) { unlink(path) }
    }

    private static func isConfigName(_ name: String, prefix: String) -> Bool {
        guard name.hasPrefix("\(prefix).") else { return false }
        let version = name.dropFirst(prefix.count + 1).utf8
        let isDigit = { (byte: UInt8) in (48...57).contains(byte) }
        if version.count == 64 { return version.allSatisfy { isDigit($0) || (97...102).contains($0) } }
        return !version.isEmpty && version.allSatisfy(isDigit)
    }

    private static func folders(in root: URL) -> [URL] {
        names(in: root)
            .map { root.appendingPathComponent($0, isDirectory: true) }
            .filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            }
    }

    private static func names(in directory: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }
}
