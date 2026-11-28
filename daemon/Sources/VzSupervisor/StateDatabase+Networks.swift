import Foundation
import SQLite3
import VzDaemonKit

/// Repository for `networks`, `network_attachments` and the default network.
extension StateDatabase {
    func insertNetwork(_ record: NetworkRecord) throws {
        try withStatement(
            """
            INSERT INTO networks
                (name, cidr, mode, nat_egress, backend, labels_json, project, stack, runtime_state, last_error, updated_at, logical_name)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        ) { statement in
            try bind(record.id, at: 1, to: statement)
            try bind(record.cidr, at: 2, to: statement)
            try bind(record.mode, at: 3, to: statement)
            try bind(Int64(record.natEgress ? 1 : 0), at: 4, to: statement)
            try bind(record.backend, at: 5, to: statement)
            try bind(try labelsJSON(record.labels), at: 6, to: statement)
            try bind(record.project, at: 7, to: statement)
            try bind(record.stack, at: 8, to: statement)
            try bind(record.runtimeState, at: 9, to: statement)
            try bind(record.lastError, at: 10, to: statement)
            try bind(record.updatedAt, at: 11, to: statement)
            try bind(record.name, at: 12, to: statement)
            try stepDone(statement)
        }
    }

    func updateNetworkRuntime(name: String, state: String, error: String?) throws {
        try withStatement(
            "UPDATE networks SET runtime_state = ?, last_error = ?, updated_at = ? WHERE name = ?;"
        ) { statement in
            try bind(state, at: 1, to: statement)
            try bind(error, at: 2, to: statement)
            try bind(ISO8601DateFormatter().string(from: Date()), at: 3, to: statement)
            try bind(name, at: 4, to: statement)
            try stepDone(statement)
        }
    }

    func deleteNetwork(name: String) throws {
        try withStatement("DELETE FROM networks WHERE name = ?;") { statement in
            try bind(name, at: 1, to: statement)
            try stepDone(statement)
            guard sqlite3_changes(handle) == 1 else {
                throw SupervisorError.database("network not found: \(name)")
            }
        }
    }

    func networks() throws -> [NetworkRecord] {
        try withStatement(
            """
            SELECT name, cidr, mode, nat_egress, backend, labels_json, project, stack,
                   runtime_state, last_error, updated_at, logical_name
            FROM networks ORDER BY name;
            """
        ) { statement in
            var records: [NetworkRecord] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                records.append(
                    NetworkRecord(
                        name: text(statement, 11),
                        id: text(statement, 0),
                        cidr: text(statement, 1),
                        mode: text(statement, 2),
                        natEgress: sqlite3_column_int(statement, 3) != 0,
                        backend: text(statement, 4),
                        labels: try labels(from: text(statement, 5)),
                        project: optionalText(statement, 6),
                        stack: optionalText(statement, 7),
                        runtimeState: text(statement, 8),
                        lastError: optionalText(statement, 9),
                        updatedAt: text(statement, 10)
                    )
                )
            }
            guard sqlite3_errcode(handle) == SQLITE_OK || sqlite3_errcode(handle) == SQLITE_DONE else {
                throw databaseError()
            }
            return records
        }
    }

    func insertAttachment(_ record: NetworkAttachmentRecord) throws {
        try withStatement(
            """
            INSERT INTO network_attachments
                (vm_id, network_name, ip, labels_json, project, stack, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """
        ) { statement in
            try bind(record.vmID, at: 1, to: statement)
            try bind(record.networkID, at: 2, to: statement)
            try bind(record.ip, at: 3, to: statement)
            try bind(try labelsJSON(record.labels), at: 4, to: statement)
            try bind(record.project, at: 5, to: statement)
            try bind(record.stack, at: 6, to: statement)
            try bind(record.updatedAt, at: 7, to: statement)
            try stepDone(statement)
        }
    }

    func updateAttachment(_ record: NetworkAttachmentRecord) throws {
        try withStatement(
            """
            UPDATE network_attachments
            SET ip = ?, labels_json = ?, project = ?, stack = ?, updated_at = ?
            WHERE vm_id = ? AND network_name = ?;
            """
        ) { statement in
            try bind(record.ip, at: 1, to: statement)
            try bind(try labelsJSON(record.labels), at: 2, to: statement)
            try bind(record.project, at: 3, to: statement)
            try bind(record.stack, at: 4, to: statement)
            try bind(record.updatedAt, at: 5, to: statement)
            try bind(record.vmID, at: 6, to: statement)
            try bind(record.networkID, at: 7, to: statement)
            try stepDone(statement)
            guard sqlite3_changes(handle) == 1 else {
                throw SupervisorError.database(
                    "attachment not found: \(record.vmID) on \(record.networkName)"
                )
            }
        }
    }

    func deleteAttachment(vmID: String, networkName: String) throws {
        try withStatement(
            "DELETE FROM network_attachments WHERE vm_id = ? AND network_name = ?;"
        ) { statement in
            try bind(vmID, at: 1, to: statement)
            try bind(networkName, at: 2, to: statement)
            try stepDone(statement)
            guard sqlite3_changes(handle) == 1 else {
                throw SupervisorError.database(
                    "attachment not found: \(vmID) on \(networkName)"
                )
            }
        }
    }

    /// Deletes every attachment row for a VM (orphan / force-purge cleanup).
    @discardableResult
    func deleteAttachments(vmID: String) throws -> Int {
        try withStatement("DELETE FROM network_attachments WHERE vm_id = ?;") { statement in
            try bind(vmID, at: 1, to: statement)
            try stepDone(statement)
            return Int(sqlite3_changes(handle))
        }
    }

    func attachments() throws -> [NetworkAttachmentRecord] {
        try withStatement(
            """
            SELECT a.vm_id, a.network_name, a.ip, a.labels_json, a.project, a.stack, a.updated_at, n.logical_name
            FROM network_attachments a JOIN networks n ON n.name = a.network_name
            ORDER BY a.network_name, a.vm_id;
            """
        ) { statement in
            var records: [NetworkAttachmentRecord] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                records.append(
                    NetworkAttachmentRecord(
                        vmID: text(statement, 0),
                        networkName: text(statement, 7),
                        networkID: text(statement, 1),
                        ip: text(statement, 2),
                        labels: try labels(from: text(statement, 3)),
                        project: optionalText(statement, 4),
                        stack: optionalText(statement, 5),
                        updatedAt: text(statement, 6)
                    )
                )
            }
            guard sqlite3_errcode(handle) == SQLITE_OK || sqlite3_errcode(handle) == SQLITE_DONE else {
                throw databaseError()
            }
            return records
        }
    }

    func setDefaultNetwork(_ record: DefaultNetworkRecord) throws {
        try withStatement(
            """
            INSERT INTO network_defaults (singleton, name, cidr, updated_at)
            VALUES (1, ?, ?, ?)
            ON CONFLICT(singleton) DO UPDATE SET
                name = excluded.name,
                cidr = excluded.cidr,
                updated_at = excluded.updated_at;
            """
        ) { statement in
            try bind(record.name, at: 1, to: statement)
            try bind(record.cidr, at: 2, to: statement)
            try bind(record.updatedAt, at: 3, to: statement)
            try stepDone(statement)
        }
    }

    func defaultNetwork() throws -> DefaultNetworkRecord? {
        try withStatement(
            "SELECT name, cidr, updated_at FROM network_defaults WHERE singleton = 1;"
        ) { statement in
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return nil }
            guard result == SQLITE_ROW else { throw databaseError() }
            return DefaultNetworkRecord(
                name: text(statement, 0),
                cidr: text(statement, 1),
                updatedAt: text(statement, 2)
            )
        }
    }
}
