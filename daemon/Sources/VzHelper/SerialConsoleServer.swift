import Darwin
import Dispatch
import Foundation
import VzDaemonKit

/// Shares the guest's serial console with `vzctl vm attach` clients over a Unix socket.
final class SerialConsoleServer: @unchecked Sendable {
    private let socketFile: UnixSocketFile
    private let listener: Int32
    private let onInput: @Sendable (Data) -> Void
    private let lock = NSLock()
    private var clients: Set<Int32> = []
    private var stopped = false

    init(path: String, onInput: @escaping @Sendable (Data) -> Void) throws {
        self.onInput = onInput
        let bound = try UnixSocketFile.listen(path: path, backlog: 4)
        listener = bound.fd
        socketFile = bound.file
        DispatchQueue.global().async { [self] in acceptLoop() }
    }

    /// Sends guest output to every client. A client that does not read for a
    /// second (a suspended terminal) is dropped instead of stalling the guest.
    func broadcast(_ data: Data) {
        lock.withLock {
            for client in clients where !SocketIO.writeAll(data, to: client) {
                clients.remove(client)
                Darwin.shutdown(client, SHUT_RDWR)
            }
        }
    }

    /// Disconnects everyone. Each client loop closes its own descriptor.
    func stop() {
        lock.withLock {
            guard !stopped else { return }
            stopped = true
            try? socketFile.unlinkIfCurrent()
            Darwin.shutdown(listener, SHUT_RDWR)
            Darwin.close(listener)
            for client in clients { Darwin.shutdown(client, SHUT_RDWR) }
            clients = []
        }
    }

    private func acceptLoop() {
        while !lock.withLock({ stopped }) {
            let client = Darwin.accept(listener, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            guard SocketIO.peerUID(client) == geteuid(), admit(client) else {
                Darwin.close(client)
                continue
            }
            DispatchQueue.global().async { [self] in readInput(from: client) }
        }
    }

    private func admit(_ client: Int32) -> Bool {
        SocketIO.setNoSigPipe(client)
        SocketIO.setSendTimeout(client, seconds: 1)
        return lock.withLock {
            if !stopped { clients.insert(client) }
            return !stopped
        }
    }

    private func readInput(from client: Int32) {
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while case let count = Darwin.read(client, &buffer, buffer.count), count > 0 {
            onInput(Data(buffer[0..<count]))
        }
        lock.withLock { _ = clients.remove(client) }
        Darwin.close(client)
    }
}
