import Darwin
import Foundation

/// The filesystem entry belongs to a particular bind, not to the path forever.
package struct UnixSocketFile {
    private let path: String
    private let device: dev_t
    private let inode: ino_t

    private init?(_ path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw UDSJSONRPCServerError.system("lstat \(path)", errno)
        }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else {
            throw UDSJSONRPCServerError.system("refusing to replace \(path)", EEXIST)
        }
        self.path = path
        device = info.st_dev
        inode = info.st_ino
    }

    /// Call before closing the listener, so another daemon cannot reclaim it
    /// between close and unlink. A replacement at the same path must survive.
    package func unlinkIfCurrent() throws {
        guard let current = try Self(path), current.device == device, current.inode == inode else { return }
        guard Darwin.unlink(path) == 0 || errno == ENOENT else {
            throw UDSJSONRPCServerError.system("unlink \(path)", errno)
        }
    }

    private func reclaimIfStale(_ address: UnsafePointer<sockaddr>, _ length: socklen_t) throws {
        // Darwin also refuses STREAM connections before listen() and when the
        // backlog is full. A DGRAM probe sees EPROTOTYPE on either live stream
        // socket, without consuming an entry in its accept queue.
        let probe = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
        guard probe >= 0 else { throw UDSJSONRPCServerError.system("socket probe", errno) }
        defer { Darwin.close(probe) }
        if Darwin.connect(probe, address, length) == 0 || errno == EPROTOTYPE {
            throw UDSJSONRPCServerError.socketInUse(path)
        }
        if errno == ENOENT { return } // The owner removed its socket during the probe.
        guard errno == ECONNREFUSED else {
            throw UDSJSONRPCServerError.system("probe \(path)", errno)
        }
        // Serialize competing reclaimers through the final identity check and
        // unlink. Normal startup on an absent path requires no lock.
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        let directory = Darwin.open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw UDSJSONRPCServerError.system("open \(parent)", errno) }
        defer { Darwin.close(directory) }
        // A parallel VM start can briefly hold this lock for a different
        // helper in the same directory. Bound the wait for an unrelated lock.
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while flock(directory, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard (code == EWOULDBLOCK || code == EINTR), ContinuousClock.now < deadline else {
                throw UDSJSONRPCServerError.system("lock \(parent)", code)
            }
            usleep(10_000)
        }
        try unlinkIfCurrent()
    }

    package static func listen(
        path: String, backlog: Int32, probeExisting: Bool = true
    ) throws -> (fd: Int32, file: Self) {
        guard !path.utf8.contains(0) else { throw UDSJSONRPCServerError.system("socket path", EINVAL) }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UDSJSONRPCServerError.system("socket", errno) }
        var bound: Self?
        do {
            guard let result = try SocketIO.withUnixAddress(path: path, { address, length in
                if probeExisting, let existing = try Self(path) {
                    try existing.reclaimIfStale(address, length)
                }
                return Darwin.bind(fd, address, length)
            }) else { throw UDSJSONRPCServerError.socketPathTooLong(path) }
            guard result == 0 else { throw UDSJSONRPCServerError.system("bind \(path)", errno) }
            guard let file = try Self(path) else {
                throw UDSJSONRPCServerError.system("bound socket \(path)", ENOENT)
            }
            bound = file
            guard fchmodat(AT_FDCWD, path, 0o600, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw UDSJSONRPCServerError.system("chmod \(path)", errno)
            }
            guard Darwin.listen(fd, backlog) == 0 else {
                throw UDSJSONRPCServerError.system("listen \(path)", errno)
            }
            return (fd, file)
        } catch {
            try? bound?.unlinkIfCurrent()
            Darwin.close(fd)
            throw error
        }
    }
}
