import Darwin
import Foundation

/// Shared low-level socket helpers for the daemons (one implementation instead of
/// per-server copies of `writeAll`/`peerUID`/timeouts).
public enum SocketIO {
    /// Writes all bytes, retrying on `EINTR`. Returns false on error/hangup/timeout.
    @discardableResult
    public static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if count < 0, errno == EINTR { continue }
                if count <= 0 { return false }
                offset += count
            }
            return true
        }
    }

    /// Effective UID of the connected UDS peer.
    public static func peerUID(_ fd: Int32) -> uid_t? {
        var credentials = xucred()
        var length = socklen_t(MemoryLayout<xucred>.size)
        let result = withUnsafeMutablePointer(to: &credentials) {
            getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, $0, &length)
        }
        return result == 0 ? credentials.cr_uid : nil
    }

    public static func setNoSigPipe(_ fd: Int32) {
        var value: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &value, socklen_t(MemoryLayout<Int32>.size))
    }

    /// `seconds <= 0` clears the timeout (blocking forever).
    public static func setReceiveTimeout(_ fd: Int32, seconds: TimeInterval) {
        var value = timeval(seconds: seconds)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    /// `seconds <= 0` clears the timeout (blocking forever).
    public static func setSendTimeout(_ fd: Int32, seconds: TimeInterval) {
        var value = timeval(seconds: seconds)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    /// True when the peer has closed its side (EOF pending) or the socket errored.
    /// Does not consume data.
    public static func peerClosed(_ fd: Int32) -> Bool {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, 0)
        if ready < 0 { return errno != EINTR }
        if ready == 0 { return false }
        if descriptor.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { return true }
        var byte: UInt8 = 0
        let peeked = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        if peeked == 0 { return true }
        if peeked < 0 { return errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR }
        return false
    }

    /// Builds a `sockaddr_un`; nil when the path does not fit `sun_path` (~104 bytes).
    public static func unixAddress(path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }

    /// Runs `body` with a `sockaddr_un` for `path` as `(sockaddr*, length)`, e.g.
    /// `SocketIO.withUnixAddress(path: p) { Darwin.connect(fd, $0, $1) }`.
    /// Returns nil (without calling `body`) when the path does not fit `sun_path`.
    /// `errno` set by `body` is preserved for the caller.
    public static func withUnixAddress<Result>(
        path: String,
        _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> Result
    ) rethrows -> Result? {
        guard var address = unixAddress(path: path) else { return nil }
        return try withUnsafePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    /// Raises the soft `RLIMIT_NOFILE` towards the hard limit (capped at `target`).
    /// launchd starts agents with a soft limit of 256, which proxies and SSE
    /// subscribers exhaust quickly. Returns the resulting soft limit.
    @discardableResult
    public static func raiseFileDescriptorLimit(target: rlim_t = 16_384) -> rlim_t {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 0 }
        var desired = min(target, limit.rlim_max)
        // macOS rejects values above OPEN_MAX for RLIMIT_NOFILE.
        desired = min(desired, rlim_t(OPEN_MAX))
        if limit.rlim_cur >= desired { return limit.rlim_cur }
        var next = limit
        next.rlim_cur = desired
        if setrlimit(RLIMIT_NOFILE, &next) == 0 { return desired }
        return limit.rlim_cur
    }
}

private extension timeval {
    init(seconds: TimeInterval) {
        guard seconds > 0 else {
            self.init(tv_sec: 0, tv_usec: 0)
            return
        }
        let whole = seconds.rounded(.down)
        self.init(
            tv_sec: Int(whole),
            tv_usec: Int32(((seconds - whole) * 1_000_000).rounded())
        )
    }
}
