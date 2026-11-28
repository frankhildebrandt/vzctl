import Darwin
import Foundation
import SQLite3
import VzDaemonKit

/// Single shared SQLite connection. All access is serialized by `connectionLock`
/// (recursive, so transaction bodies can call the statement helpers); multi-step
/// writes run in `withTransaction`, which holds the lock from BEGIN to COMMIT so
/// statements of other threads cannot interleave into the transaction and
/// `sqlite3_errmsg` always describes the caller's own failure.
final class StateDatabase: @unchecked Sendable {
    /// `PRAGMA user_version` written by the newest migration.
    static let schemaVersion: Int32 = 2
    static let busyTimeoutMilliseconds: Int32 = 5_000

    private(set) var handle: OpaquePointer?
    private let connectionLock = NSRecursiveLock()
    private var transactionDepth = 0
    let reconcileLock = NSLock()
    let leaseDuration: TimeInterval
    let leaseNow: () -> Date

    init(path: String, leaseDuration: TimeInterval = 300, leaseNow: @escaping () -> Date = Date.init) throws {
        self.leaseDuration = leaseDuration
        self.leaseNow = leaseNow
        guard sqlite3_open_v2(
            path,
            &handle,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            throw SupervisorError.database("open: \(message)")
        }
        do {
            guard chmod(path, 0o600) == 0 else {
                throw SupervisorError.system("chmod state database", errno)
            }

            sqlite3_busy_timeout(handle, Self.busyTimeoutMilliseconds)
            try execute("PRAGMA journal_mode=WAL;")
            try execute("PRAGMA foreign_keys=ON;")
            try migrate()
            try quickCheck()
        } catch {
            sqlite3_close(handle)
            handle = nil
            throw error
        }
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    /// Runs `body` in one `BEGIN IMMEDIATE` transaction while holding the
    /// connection lock. Nested calls join the outer transaction.
    func withTransaction<T>(_ body: () throws -> T) throws -> T {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        if transactionDepth > 0 {
            transactionDepth += 1
            defer { transactionDepth -= 1 }
            return try body()
        }
        try execute("BEGIN IMMEDIATE;")
        transactionDepth = 1
        defer { transactionDepth = 0 }
        do {
            let value = try body()
            try execute("COMMIT;")
            return value
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    func execute(_ sql: String) throws {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(error)
            throw SupervisorError.database(message)
        }
    }

    private func quickCheck() throws {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA quick_check;", -1, &statement, nil) == SQLITE_OK else {
            throw SupervisorError.database("could not prepare quick_check")
        }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0),
              String(cString: value) == "ok"
        else {
            throw SupervisorError.database("quick_check failed")
        }
    }

    func withStatement<T>(_ sql: String, body: (OpaquePointer) throws -> T) throws -> T {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement
        else {
            throw databaseError()
        }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    func bind(_ value: String?, at index: Int32, to statement: OpaquePointer) throws {
        let result: Int32
        if let value {
            result = sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
        } else {
            result = sqlite3_bind_null(statement, index)
        }
        guard result == SQLITE_OK else { throw databaseError() }
    }

    func bind(_ value: Int64, at index: Int32, to statement: OpaquePointer) throws {
        guard sqlite3_bind_int64(statement, index, value) == SQLITE_OK else {
            throw databaseError()
        }
    }

    func stepDone(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw databaseError() }
    }

    func text(_ statement: OpaquePointer, _ index: Int32) -> String {
        guard let value = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: value)
    }

    func optionalText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return text(statement, index)
    }

    func labelsJSON(_ labels: [String: String]) throws -> String {
        let data = try JSONEncoder().encode(labels)
        guard let value = String(data: data, encoding: .utf8) else {
            throw SupervisorError.database("labels are not UTF-8")
        }
        return value
    }

    func labels(from value: String) throws -> [String: String] {
        guard let data = value.data(using: .utf8) else {
            throw SupervisorError.database("stored labels are not UTF-8")
        }
        return try JSONDecoder().decode([String: String].self, from: data)
    }

    /// Call only while holding `connectionLock` (inside the statement helpers).
    func databaseError() -> SupervisorError {
        let message = String(cString: sqlite3_errmsg(handle))
        if sqlite3_errcode(handle) == SQLITE_CONSTRAINT {
            return SupervisorError.databaseConstraint(message)
        }
        return SupervisorError.database(message)
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
