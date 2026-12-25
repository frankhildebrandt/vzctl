import Darwin
import Foundation

enum SerialLog {
    /// Starts an empty serial log for one VM run. The log of the previous run stays
    /// next to it as `<name>.previous`, so a restart does not erase a crash.
    static func open(at url: URL) throws -> FileHandle {
        let previous = url.appendingPathExtension("previous")
        guard Darwin.rename(url.path, previous.path) == 0 || errno == ENOENT else {
            throw HelperError.system("rotate serial log", errno)
        }
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw HelperError.system("open serial log", errno) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}
