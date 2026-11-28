import Darwin
import Foundation

/// A pid plus the kernel's process start time. Signalling through an identity
/// guards against PID reuse: a recorded helper pid that now belongs to an
/// unrelated process (same pid, different start time) is never signalled.
public struct ProcessIdentity: Equatable, Sendable {
    public let pid: pid_t
    /// Start time in microseconds since the epoch (`kp_proc.p_starttime`).
    public let startMicroseconds: UInt64

    public init(pid: pid_t, startMicroseconds: UInt64) {
        self.pid = pid
        self.startMicroseconds = startMicroseconds
    }

    /// Identity of the live process `pid`, nil when it does not exist.
    public static func current(pid: pid_t) -> ProcessIdentity? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0,
              size >= MemoryLayout<kinfo_proc>.stride,
              info.kp_proc.p_pid == pid
        else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        let micros = UInt64(max(0, start.tv_sec)) * 1_000_000 + UInt64(max(0, Int64(start.tv_usec)))
        return ProcessIdentity(pid: pid, startMicroseconds: micros)
    }

    /// True while the same process (pid and start time) is still alive.
    public var isAlive: Bool { Self.current(pid: pid) == self }

    /// Sends `signal` only if `pid` still denotes this very process.
    /// Returns 0 on success or an errno value (`ESRCH` for a gone/reused pid).
    @discardableResult
    public func signal(_ signal: Int32) -> Int32 {
        guard isAlive else { return ESRCH }
        return Darwin.kill(pid, signal) == 0 ? 0 : errno
    }
}
