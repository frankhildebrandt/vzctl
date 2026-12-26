import Foundation
import SQLite3
import VzDaemonKit

/// Versioned schema migrations (`PRAGMA user_version`).
extension StateDatabase {
    /// Ordered, versioned migrations. Each runs in its own transaction together
    /// with the `user_version` bump, so a failure leaves the previous version intact.
    /// Steps are idempotent because unversioned (v0) databases from older builds
    /// already contain part of the schema.
    var migrations: [(version: Int32, apply: () throws -> Void)] {
        [
            (1, migrateBaseSchema),
            (2, migrateNetworkIdentity),
            (3, migrateStackSources),
            (4, migrateStackSourcesUpdateJob),
            (5, migrateStackRegistrations),
        ]
    }

    func migrate() throws {
        let current = try userVersion()
        guard current <= Self.schemaVersion else {
            throw SupervisorError.database(
                "state.sqlite schema v\(current) is newer than this supervisor (v\(Self.schemaVersion)); refusing to downgrade"
            )
        }
        for migration in migrations where migration.version > current {
            try withTransaction {
                try migration.apply()
                try execute("PRAGMA user_version = \(migration.version);")
            }
        }
    }

    func userVersion() throws -> Int32 {
        try withStatement("PRAGMA user_version;") { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else { throw databaseError() }
            return sqlite3_column_int(statement, 0)
        }
    }

    /// v1: base tables plus columns that older builds added via `ALTER TABLE`.
    func migrateBaseSchema() throws {
        try execute(
            """
                CREATE TABLE IF NOT EXISTS resources (
                    id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL,
                    name TEXT NOT NULL,
                    labels_json TEXT NOT NULL DEFAULT '{}',
                    state TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS journal (
                    id TEXT PRIMARY KEY,
                    stack_id TEXT NOT NULL,
                    generation INTEGER NOT NULL,
                    step TEXT NOT NULL,
                    status TEXT NOT NULL,
                    payload TEXT NOT NULL DEFAULT '{}',
                    error TEXT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS locks (
                    stack_id TEXT PRIMARY KEY,
                    holder TEXT NOT NULL,
                    expires_at TEXT NOT NULL
                );
                CREATE UNIQUE INDEX IF NOT EXISTS one_incomplete_journal_per_stack
                ON journal(stack_id)
                WHERE status IN ('pending', 'running', 'failed');
                CREATE TABLE IF NOT EXISTS networks (
                    name TEXT PRIMARY KEY,
                    cidr TEXT NOT NULL UNIQUE,
                    mode TEXT NOT NULL CHECK (mode = 'shared'),
                    nat_egress INTEGER NOT NULL DEFAULT 1,
                    backend TEXT NOT NULL DEFAULT 'vmnet',
                    labels_json TEXT NOT NULL DEFAULT '{}',
                    project TEXT,
                    stack TEXT,
                    runtime_state TEXT NOT NULL DEFAULT 'pending',
                    last_error TEXT,
                    updated_at TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS network_attachments (
                    vm_id TEXT NOT NULL,
                    network_name TEXT NOT NULL,
                    ip TEXT NOT NULL,
                    labels_json TEXT NOT NULL DEFAULT '{}',
                    project TEXT,
                    stack TEXT,
                    updated_at TEXT NOT NULL,
                    PRIMARY KEY (vm_id, network_name),
                    UNIQUE (network_name, ip),
                    FOREIGN KEY (network_name) REFERENCES networks(name) ON DELETE RESTRICT
                );
                CREATE TABLE IF NOT EXISTS network_defaults (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    name TEXT NOT NULL,
                    cidr TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS port_forwards (
                    bind TEXT NOT NULL,
                    host_port INTEGER NOT NULL,
                    guest_ip TEXT NOT NULL,
                    guest_port INTEGER NOT NULL,
                    vm_id TEXT NOT NULL,
                    source TEXT NOT NULL,
                    project TEXT NOT NULL,
                    stack TEXT NOT NULL,
                    state TEXT NOT NULL DEFAULT 'active',
                    updated_at TEXT NOT NULL,
                    PRIMARY KEY (bind, host_port)
                );
                CREATE TABLE IF NOT EXISTS stacks (
                    id TEXT PRIMARY KEY,
                    path TEXT NOT NULL UNIQUE,
                    name TEXT NOT NULL,
                    opened_at TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS edge_projects (
                    project TEXT PRIMARY KEY,
                    host_services_json TEXT NOT NULL DEFAULT '[]',
                    dns_records_json TEXT NOT NULL DEFAULT '[]',
                    ingress_json TEXT,
                    oidc_json TEXT,
                    updated_at TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS edge_meta (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    generation INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS network_resilience_policies (
                    project TEXT PRIMARY KEY,
                    stack TEXT NOT NULL,
                    probe_enabled INTEGER NOT NULL DEFAULT 1,
                    probe_url TEXT NOT NULL,
                    restart_vms INTEGER NOT NULL DEFAULT 0,
                    updated_at TEXT NOT NULL
                );
                INSERT OR IGNORE INTO edge_meta (singleton, generation) VALUES (1, 0);
            """
        )
        try addColumnIfMissing(
            table: "networks", column: "nat_egress", definition: "INTEGER NOT NULL DEFAULT 1"
        )
        try addColumnIfMissing(
            table: "networks", column: "backend", definition: "TEXT NOT NULL DEFAULT 'vmnet'"
        )
        try addColumnIfMissing(
            table: "edge_projects", column: "dns_records_json", definition: "TEXT NOT NULL DEFAULT '[]'"
        )
    }

    /// v2: preserve physical keys/FKs and live vz-net handles while adding scoped names.
    func migrateNetworkIdentity() throws {
        try addColumnIfMissing(table: "networks", column: "logical_name", definition: "TEXT")
        try execute("UPDATE networks SET logical_name = name WHERE logical_name IS NULL;")
        try execute("""
            CREATE UNIQUE INDEX IF NOT EXISTS networks_project_name
            ON networks(COALESCE(project, ''), logical_name);
            """)
    }

    func columns(of table: String) throws -> [String] {
        try withStatement("PRAGMA table_info(\(table));") { statement in
            var names: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW { names.append(text(statement, 1)) }
            return names
        }
    }

    func addColumnIfMissing(table: String, column: String, definition: String) throws {
        guard try !columns(of: table).contains(column) else { return }
        try execute("ALTER TABLE \(table) ADD COLUMN \(column) \(definition);")
    }
}
