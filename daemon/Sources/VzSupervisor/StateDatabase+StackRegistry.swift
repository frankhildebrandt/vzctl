import Foundation
import SQLite3
import VzDaemonKit

/// Repository for the `stacks` registry.
extension StateDatabase {
    func migrateStackRegistrations() throws {
        try addColumnIfMissing(table: "stacks", column: "registration_id", definition: "TEXT")
        try execute("UPDATE stacks SET registration_id = lower(hex(randomblob(16))) WHERE registration_id IS NULL;")
    }

    func listStacks() throws -> [StackRegistryRecord] {
        try withStatement(
            "SELECT id, path, name, opened_at, registration_id FROM stacks ORDER BY opened_at DESC;"
        ) { statement in
            var rows: [StackRegistryRecord] = []
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { return rows }
                guard result == SQLITE_ROW else { throw databaseError() }
                rows.append(
                    StackRegistryRecord(
                        id: text(statement, 0),
                        path: text(statement, 1),
                        name: text(statement, 2),
                        openedAt: text(statement, 3),
                        registrationID: text(statement, 4)
                    )
                )
            }
        }
    }

    func getStack(id: String) throws -> StackRegistryRecord? {
        try withStatement(
            "SELECT id, path, name, opened_at, registration_id FROM stacks WHERE id = ? LIMIT 1;"
        ) { statement in
            try bind(id, at: 1, to: statement)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return StackRegistryRecord(
                id: text(statement, 0),
                path: text(statement, 1),
                name: text(statement, 2),
                openedAt: text(statement, 3),
                registrationID: text(statement, 4)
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
            return (try upsertStack(record), true)
        }
    }

    /// Mint a fresh identity on insertion or reassignment, even if an old record
    /// is submitted again. Reopening the same directory preserves its grants.
    @discardableResult
    func upsertStack(_ record: StackRegistryRecord) throws -> StackRegistryRecord {
        try withStatement(
            """
            INSERT INTO stacks (id, path, name, opened_at, registration_id)
            VALUES (?, ?, ?, ?, lower(hex(randomblob(16))))
            ON CONFLICT(id) DO UPDATE SET
                path = excluded.path,
                name = excluded.name,
                opened_at = excluded.opened_at,
                registration_id = CASE WHEN stacks.path = excluded.path THEN stacks.registration_id
                                       ELSE excluded.registration_id END
            RETURNING registration_id;
            """
        ) { statement in
            try bind(record.id, at: 1, to: statement)
            try bind(record.path, at: 2, to: statement)
            try bind(record.name, at: 3, to: statement)
            try bind(record.openedAt, at: 4, to: statement)
            guard sqlite3_step(statement) == SQLITE_ROW else { throw databaseError() }
            var stored = record
            stored.registrationID = text(statement, 0)
            try stepDone(statement)
            return stored
        }
    }

    func deleteStack(id: String) throws {
        try withStatement("DELETE FROM stacks WHERE id = ?;") { statement in
            try bind(id, at: 1, to: statement)
            try stepDone(statement)
        }
    }
}
