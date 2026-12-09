import Foundation

/// Runtime diagnostics of the daemons with a UTC ISO-8601 time, so lines in
/// the launchd logs (`supervisor.log`, `supervisor.error.log`, …) can be
/// matched with jobs, journals and events. CLI usage errors stay unstamped.
public enum DaemonLog {
    /// Writes to stdout and flushes, for launchd's `StandardOutPath`.
    public static func info(_ message: String) {
        print(line(message))
        fflush(stdout)
    }

    /// Writes to stderr, for launchd's `StandardErrorPath`.
    public static func error(_ message: String) {
        fputs(line(message) + "\n", stderr)
    }

    static func line(_ message: String, at date: Date = Date()) -> String {
        "\(Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)) \(message)"
    }
}
