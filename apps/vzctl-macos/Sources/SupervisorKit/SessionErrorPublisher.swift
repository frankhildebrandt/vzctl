import Foundation
import Network

/// One local reader gets one snapshot. No requests, persistent reports or TCP listener.
@MainActor final class SessionErrorPublisher {
    private let listener: NWListener
    private let directoryLock: FileHandle
    private let path: String

    /// Hold a private directory lock so another app instance cannot replace an
    /// active socket. Only a leftover socket from an earlier session may be removed.
    init(state: URL) throws {
        let directory = state.appending(path: "mcp/session", directoryHint: .isDirectory)
        let socket = directory.appending(path: "errors.sock").path
        guard socket.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        else { throw SupervisorTransportError.invalidEndpoint }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        directoryLock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == geteuid(), metadata.st_mode & 0o077 == 0
        else { throw POSIXError(.EACCES) }
        if lstat(socket, &metadata) == 0 {
            guard metadata.st_mode & S_IFMT == S_IFSOCK, unlink(socket) == 0 else { throw POSIXError(.EEXIST) }
        }
        path = socket
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: socket)
        listener = try NWListener(using: parameters)
    }

    deinit {
        listener.cancel()
        var metadata = stat()
        if lstat(path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFSOCK { unlink(path) }
    }

    func start(reports: @escaping @MainActor () -> [String]) async throws {
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard self != nil, let bytes = try? JSONEncoder().encode(reports()) else {
                    connection.cancel()
                    return
                }
                connection.start(queue: .global())
                connection.send(content: bytes, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        let (states, updates) = AsyncStream<NWListener.State>.makeStream()
        defer { updates.finish() }
        listener.stateUpdateHandler = { updates.yield($0) }
        listener.start(queue: .global())
        for await state in states {
            switch state {
            case .ready: return
            case .failed(let error), .waiting(let error): throw error
            case .cancelled: throw CancellationError()
            default: continue
            }
        }
        throw CancellationError()
    }
}
