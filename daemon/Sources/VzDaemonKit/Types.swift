import Foundation

/// Shared daemon types — ADR 0002 / 0003.

public enum VzDaemonKit {
    public static let minMacOSMajor = 26
    public static let version = "0.3.0-alpha5"
}

/// Exit codes — ADR 0003.
public enum VzExit: Int32 {
    case ok = 0
    case usage = 2
    case hostTooOld = 11
}
