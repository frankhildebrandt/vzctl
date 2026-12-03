import SupervisorKit
import Foundation
import Network

public struct DockerContainerID: Hashable, Sendable {
    public let value: String

    public init?(_ value: String) {
        guard (12...64).contains(value.utf8.count),
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        self.value = value
    }
}

public enum TerminalMode: Equatable, Sendable {
    case console, shell, container(DockerContainerID)

    fileprivate var command: [String]? {
        switch self {
        case .console: nil
        case .shell: ["/bin/sh"]
        case .container(let id): ["docker", "exec", "-it", id.value, "/bin/sh"]
        }
    }
}

// Network.framework owns asynchronous socket I/O. Only bounded chunks and
// session state cross the main actor, including writes submitted by WebKit.
@MainActor
final class TerminalTransport {
    let mode: TerminalMode
    let vmID: String
    let state: URL
    private var stream: NWConnection?
    private var openingRPC: NWConnection?
    private var writable = false
    private var pending: [Data] = []
    private var unsentBytes = 0
    private var closed = false
    private var lastSize: (Int, Int)?

    init(mode: TerminalMode, vmID: String, state: URL) {
        self.mode = mode
        self.vmID = vmID
        self.state = state
    }

    static func stateDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: environment["VZCTL_STATE_DIR"] ?? home + "/Library/Application Support/vzctl")
    }

    private func consolePath() -> String {
        // StateFileName.socketComponent in VzDaemonKit, shared on the wire with the CLI.
        let hash = vmID.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
        return state.appendingPathComponent("helpers/\(String(hash, radix: 16)).console.sock").path
    }

    func run(columns: Int, rows: Int, connected: () -> Void,
             output: (Data) async throws -> Void) async throws -> Int32? {
        guard !closed else { throw CancellationError() }
        let path: String
        if let command = mode.command { path = try await shellPath(columns, rows, command: command) }
        else { path = consolePath() }
        let wire = try Self.socket(path)
        // If a detach raced vm.exec_tty, collect and retire the one-shot helper
        // socket as soon as the outstanding RPC returns.
        if closed {
            finish(wire)
            throw CancellationError()
        }
        stream = wire
        defer {
            if !closed { wire.cancel() }
            stream = nil
        }
        let timeout = Self.deadline(wire, seconds: 5)
        defer { timeout.cancel() }
        try await Self.waitUntilReady(wire)
        timeout.cancel()
        guard !closed else { throw CancellationError() }
        if mode != .console {
            let size = lastSize ?? (columns, rows)
            submit(Self.resizeFrame(size.0, size.1), to: wire)
        }
        writable = true
        for bytes in pending { send(bytes, to: wire) }
        pending.removeAll()
        connected()
        if mode == .console {
            while let chunk = try await Self.read(wire, max: 4096) { try await output(chunk) }
            return nil
        }
        while true {
            let header = try await Self.exact(wire, 5)
            let type = header[0]
            let length = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self))) }
            guard length <= 1_048_576 else { throw NativeMessage("Der TTY-Frame ist zu groß.", "The TTY frame is too large.") }
            if type == 0x05 && length == 4 {
                return try await Self.exact(wire, 4).withUnsafeBytes { Int32(littleEndian: $0.loadUnaligned(as: Int32.self)) }
            }
            guard type == 0x02 else { throw NativeMessage("Der Helper lieferte einen ungültigen TTY-Frame.", "The helper returned an invalid TTY frame.") }
            var remaining = length
            while remaining > 0 {
                guard let bytes = try await Self.read(wire, max: min(4096, remaining)) else { throw Self.disconnected }
                remaining -= bytes.count
                try await output(bytes)
            }
        }
    }

    func write(_ bytes: Data) throws {
        guard !closed else { return }
        guard unsentBytes + bytes.count <= 1_048_576 else {
            throw NativeMessage("Der Helper nimmt keine weiteren Eingaben an.", "The helper is not accepting further input.")
        }
        unsentBytes += bytes.count
        if let stream, writable { send(bytes, to: stream) }
        else { pending.append(bytes) }
    }

    func resize(columns: Int, rows: Int) {
        lastSize = (columns, rows)
        if let stream, writable, !closed, mode != .console {
            submit(Self.resizeFrame(columns, rows), to: stream)
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        pending.removeAll()
        if let stream { finish(stream) }
        // Give an already allocated helper one round trip to return its handle.
        // A stalled RPC must not hold the window's socket until the RPC timeout.
        if let openingRPC { _ = Self.deadline(openingRPC, seconds: 1) }
    }

    private func finish(_ wire: NWConnection) {
        // The final send follows all previously submitted input. Bound the
        // drain time even when a peer has stopped reading.
        let timeout = Self.deadline(wire, seconds: 1)
        let eof = mode == .console ? nil : Self.frame(0x06, Data())
        wire.send(content: eof, contentContext: .finalMessage, isComplete: true,
                  completion: .contentProcessed { _ in timeout.cancel(); wire.cancel() })
    }

    private func send(_ bytes: Data, to wire: NWConnection) {
        submit(mode == .console ? bytes : Self.frame(0x01, bytes), to: wire, inputCount: bytes.count)
    }

    private func submit(_ bytes: Data, to wire: NWConnection, inputCount: Int = 0) {
        wire.send(content: bytes, completion: .contentProcessed { [weak self] error in
            if error != nil { wire.cancel() }
            Task { @MainActor in self?.unsentBytes -= inputCount }
        })
    }

    private static func frame(_ type: UInt8, _ payload: Data) -> Data {
        var length = UInt32(payload.count).littleEndian
        return Data([type]) + withUnsafeBytes(of: &length) { Data($0) } + payload
    }

    private static func resizeFrame(_ columns: Int, _ rows: Int) -> Data {
        let size = [UInt16(columns).littleEndian, UInt16(rows).littleEndian]
        return frame(0x04, size.withUnsafeBytes { Data($0) })
    }

    private func shellPath(_ columns: Int, _ rows: Int, command: [String]) async throws -> String {
        let rpc = try Self.socket(state.appendingPathComponent("vz.sock").path)
        openingRPC = rpc
        let timeout = Self.deadline(rpc, seconds: 65) // helper RPC budget is 60 s
        defer { timeout.cancel(); rpc.cancel(); openingRPC = nil }
        let request: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "vm.exec_tty",
            "params": ["vm_id": vmID, "cmd": command, "cols": columns,
                       "rows": rows, "env": ["TERM": "xterm-256color"]] as [String: Any]
        ]
        let line = try JSONSerialization.data(withJSONObject: request) + Data([10])
        rpc.send(content: line, completion: .contentProcessed { if $0 != nil { rpc.cancel() } })
        var response = Data()
        while let chunk = try await Self.read(rpc, max: 4096) {
            let end = chunk.firstIndex(of: 10)
            response.append(contentsOf: chunk[..<(end ?? chunk.endIndex)])
            guard response.count <= 65536 else { throw NativeMessage("Die Supervisor-Antwort ist zu groß.", "The supervisor response is too large.") }
            if end != nil { break }
        }
        struct Reply: Decodable {
            struct Result: Decodable { let socket: String }
            struct Failure: Decodable { let message: String }
            let jsonrpc: String
            let id: Int
            let result: Result?
            let error: Failure?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: response),
              reply.jsonrpc == "2.0", reply.id == 1 else { throw NativeMessage("Ungültige Antwort auf vm.exec_tty.", "Invalid response to vm.exec_tty.") }
        if let error = reply.error { throw NativeMessage(verbatim: error.message) }
        let helpers = state.appendingPathComponent("helpers", isDirectory: true).standardizedFileURL
        guard let path = reply.result?.socket, path.hasPrefix("/"),
              URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL.path == helpers.path,
              !path.split(separator: "/").contains("..") else { throw NativeMessage("Ungültiger TTY-Socket des Helpers.", "The helper returned an invalid TTY socket.") }
        return path
    }

    private static let disconnected = NativeMessage("Die TTY-Verbindung wurde vor dem Exitstatus getrennt.", "The TTY disconnected before receiving an exit status.")

    private static func socket(_ path: String) throws -> NWConnection {
        guard !path.utf8.contains(0), path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        else { throw NativeMessage("Der lokale Socketpfad ist ungültig oder zu lang.", "The local socket path is invalid or too long.") }
        let connection = NWConnection(to: .unix(path: path), using: .tcp)
        connection.stateUpdateHandler = { [weak connection] state in
            if case .waiting = state { connection?.cancel() }
        }
        connection.start(queue: .global(qos: .userInitiated))
        return connection
    }

    private static func waitUntilReady(_ wire: NWConnection) async throws {
        // An empty stream write completes once the connection is ready.
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            wire.send(content: Data(), completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }

    private static func deadline(_ wire: NWConnection, seconds: Int) -> Task<Void, Never> {
        Task {
            do { try await Task.sleep(for: .seconds(seconds)); wire.cancel() } catch {}
        }
    }

    private static func read(_ wire: NWConnection, max: Int) async throws -> Data? {
        try await withCheckedThrowingContinuation { result in
            wire.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, _, error in
                if let data, !data.isEmpty { result.resume(returning: data) }
                else if let error { result.resume(throwing: error) }
                else { result.resume(returning: nil) }
            }
        }
    }

    private static func exact(_ wire: NWConnection, _ count: Int) async throws -> Data {
        var bytes = Data()
        while bytes.count < count {
            guard let part = try await read(wire, max: count - bytes.count) else { throw disconnected }
            bytes.append(part)
        }
        return bytes
    }
}
