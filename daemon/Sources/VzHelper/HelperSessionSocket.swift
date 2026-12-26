import Darwin
import Foundation
import VzDaemonKit

/// Private one-shot Unix socket that hands an upgraded guest stream to one opener.
struct HelperSessionSocket {
    let path: String
    let sessionID: String
    private let listener: Int32
    private let socketFile: UnixSocketFile

    /// The name stays short on purpose: the state directory plus a full VM ID and
    /// UUID would exceed the macOS `sun_path` limit of 104 bytes.
    init(prefix: String, vmID: String, stateDirectory: URL) throws {
        let helpers = stateDirectory.appendingPathComponent("helpers", isDirectory: true)
        try FileManager.default.createDirectory(
            at: helpers,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        sessionID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
        let vmToken = StateFileName.component(vmID).suffix(8)
        path = helpers.appendingPathComponent("\(prefix)-\(vmToken)-\(sessionID).sock").path
        let bound = try UnixSocketFile.listen(path: path, backlog: 1, probeExisting: false)
        listener = bound.fd
        socketFile = bound.file
    }

    /// Waits for the opener and retires the socket. Nil when nobody connects in
    /// time: an opener can disappear right after it asked for the session.
    func acceptOnce(timeoutMilliseconds: Int32 = 65_000) -> Int32? {
        defer {
            try? socketFile.unlinkIfCurrent()
            Darwin.close(listener)
        }
        var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        var ready: Int32
        repeat {
            ready = Darwin.poll(&descriptor, 1, timeoutMilliseconds)
        } while ready < 0 && errno == EINTR
        guard ready > 0 else { return nil }
        let client = Darwin.accept(listener, nil, nil)
        guard client >= 0 else { return nil }
        SocketIO.setNoSigPipe(client)
        return client
    }
}
