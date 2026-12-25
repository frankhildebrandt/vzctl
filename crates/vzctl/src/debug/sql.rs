use std::borrow::Cow;

const BLOCKED_KEYWORDS: &[&str] = &[
    "INSERT",
    "UPDATE",
    "DELETE",
    "DROP",
    "CREATE",
    "ALTER",
    "TRUNCATE",
    "GRANT",
    "REVOKE",
    "COPY",
    "CALL",
    "EXEC",
    "EXECUTE",
    "MERGE",
    "REPLACE",
    "LOAD",
    "IMPORT",
    "EXPORT",
    "SET",
    "USE",
    "LOCK",
    "UNLOCK",
    "RENAME",
    "HANDLER",
    "PREPARE",
    "DEALLOCATE",
    // Transaction control: the query runs inside a READ ONLY transaction
    // opened by vzctl and must not end or replace it.
    "BEGIN",
    "START",
    "COMMIT",
    "ROLLBACK",
    "END",
    "SAVEPOINT",
    "RELEASE",
    "RESET",
    "DISCARD",
    // Write-capable or server-side side effects.
    "INTO",
    "DO",
    "VACUUM",
    "ANALYZE",
    "REINDEX",
    "CLUSTER",
    "REFRESH",
    "LISTEN",
    "NOTIFY",
    "COMMENT",
    "OUTFILE",
    "DUMPFILE",
    "LOAD_FILE",
    "SET_CONFIG",
    "LO_IMPORT",
    "LO_EXPORT",
    "PG_READ_FILE",
    "PG_READ_BINARY_FILE",
    "PG_LS_DIR",
    "PG_TERMINATE_BACKEND",
    "PG_CANCEL_BACKEND",
    "PG_RELOAD_CONF",
    "DBLINK",
    "DBLINK_EXEC",
];

/// Postgres: every query runs in an explicit read-only transaction that is
/// rolled back. Works through poolers (unlike `PGOPTIONS`) and is the primary
/// guard; the keyword denylist above is the second layer (F63).
pub(crate) const PSQL_BEGIN_READ_ONLY: &str = "BEGIN TRANSACTION READ ONLY";
/// MySQL/MariaDB: session access mode set on connect (`--init-command`).
pub(crate) const MYSQL_INIT_READ_ONLY: &str = "SET SESSION TRANSACTION READ ONLY";

/// Returns Ok(normalized SQL) or an error message for non read-only statements.
pub(crate) fn validate_read_only_sql(sql: &str) -> Result<String, String> {
    let trimmed = sql.trim();
    if trimmed.is_empty() {
        return Err("SQL must not be empty".into());
    }
    if trimmed.contains('\\') {
        return Err("psql meta-commands are not allowed".into());
    }
    if contains_statement_separator(trimmed) {
        return Err("only a single SQL statement is allowed".into());
    }
    let upper = trimmed.to_ascii_uppercase();
    for keyword in BLOCKED_KEYWORDS {
        if contains_keyword(&upper, keyword) {
            return Err(format!("statement contains blocked keyword {keyword}"));
        }
    }
    let first = first_keyword(&upper).ok_or_else(|| "could not parse SQL statement".to_string())?;
    if !matches!(
        first.as_ref(),
        "SELECT" | "EXPLAIN" | "SHOW" | "DESCRIBE" | "DESC" | "WITH"
    ) {
        return Err(format!(
            "only read-only statements are allowed (got {first})"
        ));
    }
    Ok(trimmed.to_string())
}

/// Bounds a row-returning query that has no `LIMIT` yet. `SHOW`, `DESCRIBE` and
/// `EXPLAIN` do not accept or need one.
pub(crate) fn with_row_limit(sql: &str, max_rows: u32) -> String {
    let upper = sql.to_ascii_uppercase();
    let returns_rows = matches!(upper.split_whitespace().next(), Some("SELECT" | "WITH"));
    if returns_rows && !contains_keyword(&upper, "LIMIT") {
        format!("{sql} LIMIT {}", max_rows.max(1))
    } else {
        sql.to_string()
    }
}

fn first_keyword(sql: &str) -> Option<Cow<'_, str>> {
    let mut words = sql.split_whitespace();
    let first = words.next()?;
    if first == "WITH" {
        for word in words {
            let upper = word.to_ascii_uppercase();
            if upper == "SELECT" || upper == "EXPLAIN" {
                return Some(Cow::Owned(upper));
            }
        }
        return Some(Cow::Borrowed("WITH"));
    }
    Some(Cow::Owned(first.to_string()))
}

fn contains_keyword(haystack: &str, keyword: &str) -> bool {
    haystack
        .split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
        .any(|word| word == keyword)
}

fn contains_statement_separator(sql: &str) -> bool {
    let mut in_single = false;
    let mut in_double = false;
    let mut chars = sql.chars().peekable();
    while let Some(ch) = chars.next() {
        match ch {
            '\'' if !in_double => {
                if in_single && chars.peek() == Some(&'\'') {
                    chars.next();
                } else {
                    in_single = !in_single;
                }
            }
            '"' if !in_single => in_double = !in_double,
            ';' if !in_single && !in_double => return true,
            _ => {}
        }
    }
    false
}

pub(crate) fn build_psql_argv(
    host: &str,
    port: u16,
    user: &str,
    database: &str,
    sql: &str,
) -> Vec<String> {
    vec![
        "psql".into(),
        "-X".into(),
        "-q".into(),
        "-v".into(),
        "ON_ERROR_STOP=1".into(),
        "-h".into(),
        host.into(),
        "-p".into(),
        port.to_string(),
        "-U".into(),
        user.into(),
        "-d".into(),
        database.into(),
        "-P".into(),
        "pager=off".into(),
        "-P".into(),
        "footer=off".into(),
        "-A".into(),
        "-F".into(),
        "\t".into(),
        "-c".into(),
        PSQL_BEGIN_READ_ONLY.into(),
        "-c".into(),
        sql.into(),
        "-c".into(),
        "ROLLBACK".into(),
    ]
}

pub(crate) fn build_mysql_argv(
    host: &str,
    port: u16,
    user: &str,
    database: &str,
    sql: &str,
) -> Vec<String> {
    vec![
        "mysql".into(),
        format!("--init-command={MYSQL_INIT_READ_ONLY}"),
        "-h".into(),
        host.into(),
        "-P".into(),
        port.to_string(),
        "-u".into(),
        user.into(),
        "-D".into(),
        database.into(),
        "-B".into(),
        "-e".into(),
        sql.into(),
    ]
}

/// Splits the header line and the rows of tab-separated client output.
///
/// Blank lines are rows too: psql prints one for a single NULL or empty column.
pub(crate) fn parse_tsv(stdout: &str) -> (Vec<String>, Vec<Vec<String>>) {
    let mut lines = stdout
        .lines()
        .map(|line| line.split('\t').map(str::to_string).collect());
    (lines.next().unwrap_or_default(), lines.collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_select() {
        assert!(validate_read_only_sql("select 1").is_ok());
    }

    #[test]
    fn rejects_insert() {
        assert!(validate_read_only_sql("INSERT INTO t VALUES (1)").is_err());
    }

    #[test]
    fn rejects_multi_statement() {
        assert!(validate_read_only_sql("SELECT 1; SELECT 2").is_err());
    }

    #[test]
    fn rejects_transaction_escape_and_side_effects() {
        for sql in [
            "COMMIT",
            "ROLLBACK",
            "select 1 into newtable",
            "SELECT * FROM t INTO OUTFILE '/tmp/x'",
            "select set_config('default_transaction_read_only','off',false)",
            "select lo_export(1, '/tmp/x')",
            "select pg_read_file('/etc/passwd')",
            "select load_file('/etc/passwd')",
            "explain analyze select 1",
            "select dblink_exec('x', 'drop table t')",
            "select pg_terminate_backend(1)",
        ] {
            assert!(validate_read_only_sql(sql).is_err(), "{sql}");
        }
        assert!(validate_read_only_sql("select count(*) from users where name = 'x'").is_ok());
    }

    #[test]
    fn psql_runs_query_in_read_only_transaction() {
        let argv = build_psql_argv("127.0.0.1", 5432, "u", "db", "select 1");
        let position = |needle: &str| argv.iter().position(|arg| arg == needle).unwrap();
        assert!(argv.contains(&"-X".to_string()));
        assert!(argv.contains(&"ON_ERROR_STOP=1".to_string()));
        assert!(position(PSQL_BEGIN_READ_ONLY) < position("select 1"));
        assert!(position("select 1") < position("ROLLBACK"));
    }

    #[test]
    fn mysql_sets_read_only_session() {
        let argv = build_mysql_argv("127.0.0.1", 3306, "u", "db", "select 1");
        assert_eq!(argv[1], "--init-command=SET SESSION TRANSACTION READ ONLY");
    }

    #[test]
    fn row_limit_applies_only_to_unbounded_queries() {
        for (sql, expected) in [
            ("select 1", "select 1 LIMIT 5"),
            (
                "select rate_limits from t",
                "select rate_limits from t LIMIT 5",
            ),
            ("select 1 limit 2", "select 1 limit 2"),
            ("SHOW TABLES", "SHOW TABLES"),
            ("describe users", "describe users"),
            ("explain select 1", "explain select 1"),
        ] {
            assert_eq!(with_row_limit(sql, 5), expected);
        }
    }

    #[test]
    fn clients_print_the_header_the_parser_expects() {
        let psql = build_psql_argv("h", 5432, "u", "db", "select 1");
        assert!(!psql.contains(&"-t".to_string()));
        assert!(psql.contains(&"footer=off".to_string()));
        let mysql = build_mysql_argv("h", 3306, "u", "db", "select 1");
        assert!(!mysql.contains(&"-N".to_string()));
    }

    #[test]
    fn tsv_keeps_every_row_below_the_header() {
        let (columns, rows) = parse_tsv("a\tb\n1\t\n2\tx\n");
        assert_eq!(columns, ["a", "b"]);
        assert_eq!(rows, [["1", ""], ["2", "x"]]);
        assert_eq!(parse_tsv("n\n\nz\n").1, [[""], ["z"]]);
        assert_eq!(parse_tsv(""), (vec![], vec![]));
    }
}
