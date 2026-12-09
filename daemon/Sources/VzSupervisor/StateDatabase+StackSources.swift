import Foundation
import SQLite3
import VzDaemonKit

/// Host-side switches for a stack's Git sources. They live here, not in the
/// stack YAML, so toggling them never dirties the watched checkout.
struct StackSourcesSettings: Equatable, Sendable {
    var autoApply = false
    /// No fetch or auto-apply before this time; `.distantFuture` pauses until resumed.
    var pausedUntil: Date?
    /// Hash of the hooks the user approved (`hooks_hash` of `stack sources status`).
    var trustedHooksHash: String?
    /// A pulled update that still waits for an apply (confirmation or a failure).
    var pending: JSONValue?
    /// The update job that was running; survives a supervisor restart so a
    /// lost job ends as a visible failure instead of silently vanishing.
    var updateJob: StackSourcesUpdateJob?

    func isPaused(at now: Date) -> Bool {
        pausedUntil.map { $0 > now } ?? false
    }
}

struct StackSourcesUpdateJob: Equatable, Sendable {
    let id: String
    let startedAt: Date
}

/// Repository for `stack_sources` (schema v3, update job since v4).
extension StateDatabase {
    func migrateStackSources() throws {
        try execute(
            """
            CREATE TABLE IF NOT EXISTS stack_sources (
                stack_id TEXT PRIMARY KEY,
                auto_apply INTEGER NOT NULL DEFAULT 0,
                paused_until TEXT,
                trusted_hooks_hash TEXT,
                pending_json TEXT,
                updated_at TEXT NOT NULL
            );
            """
        )
    }

    func migrateStackSourcesUpdateJob() throws {
        try execute(
            """
            ALTER TABLE stack_sources ADD COLUMN update_job_id TEXT;
            ALTER TABLE stack_sources ADD COLUMN update_job_started_at TEXT;
            """
        )
    }

    func stackSourcesSettings(stackID: String) throws -> StackSourcesSettings {
        try withStatement(
            """
            SELECT auto_apply, paused_until, trusted_hooks_hash, pending_json,
                   update_job_id, update_job_started_at
            FROM stack_sources WHERE stack_id = ? LIMIT 1;
            """
        ) { statement in
            try bind(stackID, at: 1, to: statement)
            guard sqlite3_step(statement) == SQLITE_ROW else { return StackSourcesSettings() }
            return StackSourcesSettings(
                autoApply: sqlite3_column_int(statement, 0) != 0,
                pausedUntil: optionalText(statement, 1).flatMap(Self.parseDate),
                trustedHooksHash: optionalText(statement, 2),
                pending: optionalText(statement, 3).flatMap(Self.parseJSON),
                updateJob: optionalText(statement, 4).map { id in
                    StackSourcesUpdateJob(
                        id: id,
                        startedAt: optionalText(statement, 5).flatMap(Self.parseDate) ?? .distantPast
                    )
                }
            )
        }
    }

    func saveStackSourcesSettings(_ settings: StackSourcesSettings, stackID: String) throws {
        try withStatement(
            """
            INSERT INTO stack_sources (stack_id, auto_apply, paused_until, trusted_hooks_hash, pending_json,
                                       update_job_id, update_job_started_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(stack_id) DO UPDATE SET
                auto_apply = excluded.auto_apply,
                paused_until = excluded.paused_until,
                trusted_hooks_hash = excluded.trusted_hooks_hash,
                pending_json = excluded.pending_json,
                update_job_id = excluded.update_job_id,
                update_job_started_at = excluded.update_job_started_at,
                updated_at = excluded.updated_at;
            """
        ) { statement in
            try bind(stackID, at: 1, to: statement)
            try bind(settings.autoApply ? 1 : 0, at: 2, to: statement)
            try bind(settings.pausedUntil.map(Self.formatDate), at: 3, to: statement)
            try bind(settings.trustedHooksHash, at: 4, to: statement)
            try bind(try settings.pending.map(Self.encodeJSON), at: 5, to: statement)
            try bind(settings.updateJob?.id, at: 6, to: statement)
            try bind(settings.updateJob.map { Self.formatDate($0.startedAt) }, at: 7, to: statement)
            try bind(Self.formatDate(Date()), at: 8, to: statement)
            try stepDone(statement)
        }
    }

    func deleteStackSourcesSettings(stackID: String) throws {
        try withStatement("DELETE FROM stack_sources WHERE stack_id = ?;") { statement in
            try bind(stackID, at: 1, to: statement)
            try stepDone(statement)
        }
    }

    private static func parseDate(_ text: String) -> Date? {
        ISO8601DateFormatter().date(from: text)
    }

    private static func formatDate(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    private static func parseJSON(_ text: String) -> JSONValue? {
        text.data(using: .utf8).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
    }

    private static func encodeJSON(_ value: JSONValue) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }
}
