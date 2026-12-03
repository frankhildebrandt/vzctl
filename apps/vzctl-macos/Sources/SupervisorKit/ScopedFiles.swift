import Darwin
import Foundation

public enum HostLinks {
    public static func webURL(_ text: String) throws -> URL {
        guard (text.hasPrefix("https://") || text.hasPrefix("http://")),
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let url = URL(string: text, encodingInvalidCharacters: false),
              let host = url.host, !host.isEmpty else { throw SettingsError.invalidURL }
        return url
    }
}

/// All child paths are capabilities relative to an open directory. Never follow
/// symlinks in a component, including a dangling link at the destination.
final class ScopedDirectory {
    let fd: Int32
    private init(fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    init(root: URL, create: Bool = false) throws {
        guard root.isFileURL, root.path.hasPrefix("/") else { throw SettingsError.invalidPath }
        if create { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700]) }
        fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.failure() }
    }

    static func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    func directory(_ name: String, create: Bool) throws -> ScopedDirectory {
        try Self.checkName(name)
        if create, mkdirat(fd, name, 0o700) < 0, errno != EEXIST { throw Self.failure() }
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw Self.failure() }
        return ScopedDirectory(fd: child)
    }

    private static func checkName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0)
        else { throw SettingsError.invalidPath }
    }

    func exists(_ name: String) throws -> Bool {
        try Self.checkName(name)
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) < 0 {
            if errno == ENOENT { return false }
            throw Self.failure()
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw SettingsError.invalidPath }
        return true
    }

    func read(_ name: String) throws -> String {
        try Self.checkName(name)
        let file = openat(fd, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw Self.failure() }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= 16 * 1024 * 1024 else { throw SettingsError.invalidDocument }
        guard let text = String(data: try handle.readToEnd() ?? Data(), encoding: .utf8) else {
            throw SettingsError.invalidDocument
        }
        return text
    }

    func withLock<T>(_ name: String, _ operation: () throws -> T) throws -> T {
        try Self.checkName(name)
        let lock = openat(fd, name, O_RDONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Self.failure() }
        defer { close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw SettingsError.invalidPath }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw SettingsError.busy }
        return try operation()
    }

    /// The staged inode already has its final permissions before the first byte is written.
    func stage(_ text: String, as name: String, preserveMode: Bool = false) throws -> PendingFile {
        let present = try exists(name)
        var info = stat()
        var mode: mode_t = 0o600
        if present && preserveMode {
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.failure() }
            mode = info.st_mode & 0o777
        }
        let temp = ".vzctl-" + UUID().uuidString
        let file = openat(fd, temp, O_CREAT | O_EXCL | O_CLOEXEC | O_WRONLY, 0o600)
        guard file >= 0 else { throw Self.failure() }
        let pending = PendingFile(directory: self, temp: temp, target: name)
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        try handle.write(contentsOf: Data(text.utf8))
        guard fchmod(file, mode) == 0 else { throw Self.failure() }
        try handle.synchronize()
        return pending
    }

    final class PendingFile {
        let directory: ScopedDirectory
        let temp, target: String
        var committed = false
        init(directory: ScopedDirectory, temp: String, target: String) {
            self.directory = directory
            self.temp = temp
            self.target = target
        }
        deinit { if !committed { unlinkat(directory.fd, temp, 0) } }

        /// Publish the secret first so a config never references a missing file.
        /// macOS can keep the previous inode at the private temp name until the
        /// config commits, without ever reading the old secret into the app.
        func publishSecret(with config: PendingFile) throws {
            try directory.withLock(".uplink-secret.lock") {
                let existed = try directory.exists(target)
                let flag = UInt32(existed ? RENAME_SWAP : RENAME_EXCL)
                guard renameatx_np(directory.fd, temp, directory.fd, target, flag) == 0 else {
                    throw ScopedDirectory.failure()
                }
                do { try config.commit() } catch {
                    if existed {
                        guard renameat(directory.fd, temp, directory.fd, target) == 0 else { throw ScopedDirectory.failure() }
                    } else {
                        guard unlinkat(directory.fd, target, 0) == 0 else { throw ScopedDirectory.failure() }
                    }
                    throw error
                }
                // deinit unlinks the old inode after a successful swap.
            }
        }

        func commit() throws {
            guard renameat(directory.fd, temp, directory.fd, target) == 0 else { throw ScopedDirectory.failure() }
            committed = true
        }
    }
}
