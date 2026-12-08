import Foundation

public enum GuestLogLevel: Int, CaseIterable, Sendable {
    case all, trace, debug, info, warn, error, fatal

    public var name: String { String(describing: self).uppercased() }

    fileprivate init(_ value: String?) {
        switch value?.lowercased() {
        case "trace": self = .trace
        case "debug": self = .debug
        case "info": self = .info
        case "warn", "warning": self = .warn
        case "err", "error": self = .error
        case "fatal", "panic": self = .fatal
        default: self = .all
        }
    }
}

extension GuestLogLine {
    /// The parsed level; `.all` when the line has none or an unknown one.
    public var severity: GuestLogLevel { GuestLogLevel(level) }
}

public struct GuestLogFilter {
    public var text = ""
    public var minimumLevel = GuestLogLevel.all
    public init() {}

    public func apply(to lines: [GuestLogLine]) -> [GuestLogLine] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty || minimumLevel != .all else { return lines }
        let terms = query.split(separator: "|").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return lines.filter { line in
            GuestLogLevel(line.level).rawValue >= minimumLevel.rawValue
                && (query.isEmpty || terms.contains { line.text.localizedCaseInsensitiveContains($0) })
        }
    }
}
