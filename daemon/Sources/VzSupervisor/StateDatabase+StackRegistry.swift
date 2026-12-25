import Foundation
import SQLite3
import VzDaemonKit

/// Repository for the `stacks` registry.
extension StateDatabase {
    func listStacks() throws -> [StackRegistryRecord] {
        try withStatement(
            "SELECT id, path, name, opened_at FROM stacks ORDER BY opened_at DESC;"
        ) { statement in
            var rows: [StackRegistryRecord] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                rows.append(
                    StackRegistryRecord(
                        id: text(statement, 0),
                        path: text(statement, 1),
                        name: text(statement, 2),
                        openedAt: text(statement, 3)
                    )
                )
            }
            return rows
        }
    }

    func getStack(id: String) throws -> StackRegistryRecord? {
        try withStatement(
            "SELECT id, path, name, opened_at FROM stacks WHERE id = ? LIMIT 1;"
        ) { statement in
            try bind(id, at: 1, to: statement)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return StackRegistryRecord(
                id: text(statement, 0),
                path: text(statement, 1),
                name: text(statement, 2),
                openedAt: text(statement, 3)
            )
        }
    }

    /// Registers the stack directory `path` unless a client did so before.
    /// Returns whether the entry is new.
    @discardableResult
    func registerStack(path: String, name: String) throws -> (record: StackRegistryRecord, added: Bool) {
        let path = RestStackStore.canonicalPath(path)
        return try withTransaction {
            let known = try listStacks()
            if let existing = known.first(where: { RestStackStore.canonicalPath($0.path) == path }) {
                return (existing, false)
            }
            let record = StackRegistryRecord(
                id: RestStackStore.freeStackID(for: path, taken: Set(known.map(\.id))),
                path: path, name: name, openedAt: ISO8601DateFormatter().string(from: Date())
            )
            try upsertStack(record)
            return (record, true)
        }
    }

    func upsertStack(_ record: StackRegistryRecord) throws {
        try withStatement(
            """
            INSERT INTO stacks (id, path, name, opened_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                path = excluded.path,
                name = excluded.name,
                opened_at = excluded.opened_at;
            """
        ) { statement in
            try bind(record.id, at: 1, to: statement)
            try bind(record.path, at: 2, to: statement)
            try bind(record.name, at: 3, to: statement)
            try bind(record.openedAt, at: 4, to: statement)
            try stepDone(statement)
        }
    }

    func deleteStack(id: String) throws {
        try withStatement("DELETE FROM stacks WHERE id = ?;") { statement in
            try bind(id, at: 1, to: statement)
            try stepDone(statement)
        }
    }
}
