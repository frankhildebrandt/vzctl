import Darwin
import Foundation
import Testing
@testable import NativeToolsKit

private struct WireFailure: Error {}
private struct Peer {
    let fd: Int32

    func read(_ count: Int) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let n = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + offset, count - offset, 0) }
            guard n > 0 else { throw WireFailure() }
            offset += n
        }
        return data
    }

    func write(_ data: Data) throws {
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { send(fd, $0.baseAddress! + offset, data.count - offset, 0) }
            guard n > 0 else { throw WireFailure() }
            offset += n
        }
    }

    func eof() -> Bool {
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, 0) == 0
    }

    func rpc() throws -> [String: Any] {
        var bytes = Data()
        while bytes.count < 4096 {
            let byte = try read(1)
            if byte == Data([10]) { break }
            bytes.append(byte)
        }
        let request = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(request["method"] as? String == "vm.exec_tty")
        #expect(request["id"] as? Int == 1)
        return try #require(request["params"] as? [String: Any])
    }
}

/// Each listener accepts exactly one client. Short private paths also exercise
/// the actual AF_UNIX address limit on macOS.
private final class TerminalLab {
    let state: URL
    private var listeners: [Int32] = []
    private let workers = DispatchGroup()

    init() throws {
        state = URL(fileURLWithPath: "/tmp/vzty-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: state.appendingPathComponent("helpers"), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    func listen(_ name: String, _ serve: @Sendable @escaping (Peer) throws -> Void) throws {
        let path = state.appendingPathComponent(name).path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw WireFailure() }
        listeners.append(fd)
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard status == 0, Darwin.listen(fd, 1) == 0 else { throw WireFailure() }
        DispatchQueue.global().async(group: workers) {
            var listener = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&listener, 1, 5000) > 0 else { Issue.record("Kein Socket-Client: \(name)"); return }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { Issue.record("accept: \(name)"); return }
            defer { Darwin.close(client) }
            var ignore: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &ignore, 4)
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            do { try serve(Peer(fd: client)) } catch { Issue.record("Test-Socket \(name): \(error)") }
        }
    }

    func done() async {
        await withCheckedContinuation { result in workers.notify(queue: .global()) { result.resume() } }
    }

    deinit {
        for fd in listeners { Darwin.close(fd) }
        try? FileManager.default.removeItem(at: state)
    }
}

@Test @MainActor func consoleAndShellRouteBytesIndependentlyAndDecodeFragmentedFrames() async throws {
    let lab = try TerminalLab()
    let vm = "edge-dmz/host"
    let console = TerminalTransport(mode: .console, vmID: vm, state: lab.state)
    let shell = TerminalTransport(mode: .shell, vmID: vm, state: lab.state)
    defer { console.close(); shell.close() }
    let input = Data([0, 0xff, 0xc3, 0xa4, 13])
    let output = Data(repeating: 0x41, count: 4095) + Data([0xe2, 0x82, 0xac, 255, 0])
    let shellPath = lab.state.appendingPathComponent("helpers/exec.sock").path
    try lab.listen("vz.sock") { peer in
        let params = try peer.rpc()
        #expect(params["vm_id"] as? String == vm)
        #expect(params["cmd"] as? [String] == ["/bin/sh"])
        #expect(params["env"] as? [String: String] == ["TERM": "xterm-256color"])
        #expect(params["cols"] as? Int == 80 && params["rows"] as? Int == 24)
        try peer.write(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"socket\":\"\(shellPath)\"}}\n".utf8))
    }
    try lab.listen("helpers/exec.sock") { peer in
        #expect(try peer.read(9) == Data([4,4,0,0,0,80,0,24,0]))
        #expect(try peer.read(10) == Data([1,5,0,0,0]) + input)
        #expect(try peer.read(9) == Data([4,4,0,0,0,44,1,1,1]))
        // A 4100-byte frame, including a split UTF-8 scalar at the bridge limit.
        for byte: UInt8 in [2,4,16,0,0] { try peer.write(Data([byte])); usleep(3000) }
        try peer.write(output + Data([5,4,0,0,0,1,2,0,0]))
        #expect(peer.eof())
    }
    try lab.listen("helpers/ba320be74baa0535.console.sock") { peer in
        #expect(try peer.read(3) == Data([0,0xff,67]))
        try peer.write(Data([67,0,0xff]))
        #expect(peer.eof())
    }
    try shell.write(input)
    var consoleBytes = Data(), shellBytes = Data()
    let attach = Task {
        try await console.run(columns: 90, rows: 30) {
            console.resize(columns: 123, rows: 45)
            try? console.write(Data([0,0xff,67]))
        } output: { bytes in
            consoleBytes.append(bytes)
            if consoleBytes.count == 3 { console.close() }
        }
    }
    let status = try await shell.run(columns: 80, rows: 24) {
        shell.resize(columns: 300, rows: 257)
    } output: { bytes in shellBytes.append(bytes) }
    _ = await attach.result
    #expect(consoleBytes == Data([67,0,0xff]))
    #expect(shellBytes == output)
    #expect(status == 513)
    await lab.done()
}

@Test @MainActor func missingCapabilityAndTruncatedOrOversizedFramesAreVisible() async throws {
    for reply in ["capability", "truncated", "oversized"] {
        let lab = try TerminalLab()
        let path = lab.state.appendingPathComponent("helpers/t.sock").path
        let shell = TerminalTransport(mode: .shell, vmID: "test", state: lab.state)
        try lab.listen("vz.sock") { peer in
            _ = try peer.rpc()
            let field = reply == "capability" ? "\"error\":{\"message\":\"missing exec_tty\"}" : "\"result\":{\"socket\":\"\(path)\"}"
            try peer.write(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\(field)}\n".utf8))
        }
        if reply != "capability" {
            try lab.listen("helpers/t.sock") { peer in
                _ = try peer.read(9)
                try peer.write(reply == "truncated" ? Data([2,4,0,0]) : Data([2,1,0,16,0]))
            }
        }
        do {
            _ = try await shell.run(columns: 80, rows: 24, connected: {}, output: { _ in })
            Issue.record("Erwarteter Verbindungsfehler fehlt")
        } catch {
            if reply == "capability" { #expect(error.localizedDescription == "missing exec_tty") }
            else { #expect(error.localizedDescription.contains("TTY")) }
        }
        shell.close()
        await lab.done()
    }
}

@Test @MainActor func containerShellUsesOnlyItsVMAndFixedDockerArguments() async throws {
    let id = try #require(DockerContainerID("abcdef123456"))
    #expect(DockerContainerID("--privileged") == nil)
    #expect(DockerContainerID("abcdef123456 /bin/bash") == nil)
    for vm in ["red/engine", "blue/other-engine"] {
        let lab = try TerminalLab()
        let shell = TerminalTransport(mode: .container(id), vmID: vm, state: lab.state)
        let path = lab.state.appendingPathComponent("helpers/container.sock").path
        try lab.listen("vz.sock") { peer in
            let params = try peer.rpc()
            #expect(params["vm_id"] as? String == vm)
            #expect(params["cmd"] as? [String] == ["docker", "exec", "-it", id.value, "/bin/sh"])
            try peer.write(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"socket\":\"\(path)\"}}\n".utf8))
        }
        try lab.listen("helpers/container.sock") { peer in
            #expect(try peer.read(9) == Data([4,4,0,0,0,80,0,24,0]))
            #expect(try peer.read(6) == Data([1,1,0,0,0,65]))
            try peer.write(Data([2,1,0,0,0,66,5,4,0,0,0,0,0,0,0]))
            #expect(peer.eof())
        }
        var output = Data()
        let status = try await shell.run(columns: 80, rows: 24) {
            try? shell.write(Data([65]))
        } output: { output.append($0) }
        #expect(output == Data([66]) && status == 0)
        await lab.done()
    }
}

@Test @MainActor func detachFlushesPriorInputAndEOFOnItsOwnConnection() async throws {
    let lab = try TerminalLab()
    let path = lab.state.appendingPathComponent("helpers/t.sock").path
    try lab.listen("vz.sock") { peer in
        _ = try peer.rpc()
        try peer.write(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"socket\":\"\(path)\"}}\n".utf8))
    }
    try lab.listen("helpers/t.sock") { peer in
        _ = try peer.read(9)
        #expect(try peer.read(11) == Data([1,1,0,0,0,65, 6,0,0,0,0]))
        #expect(peer.eof())
    }
    let shell = TerminalTransport(mode: .shell, vmID: "lab", state: lab.state)
    _ = try? await shell.run(columns: 80, rows: 24) {
        try? shell.write(Data([65]))
        shell.close()
        shell.close()
    } output: { _ in Issue.record("Unerwartete Ausgabe") }
    await lab.done()
}

@Test @MainActor func closingDuringShellOpenRetiresALateHandleOrAStalledRPC() async throws {
    for lateHandle in [true, false] {
        let lab = try TerminalLab()
        let received = AsyncStream<Void>.makeStream()
        let path = lab.state.appendingPathComponent("helpers/late.sock").path
        let releaseReply = DispatchSemaphore(value: 0)
        try lab.listen("vz.sock") { peer in
            _ = try peer.rpc()
            received.continuation.yield()
            guard releaseReply.wait(timeout: .now() + 3) == .success else { throw WireFailure() }
            if lateHandle {
                try peer.write(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"socket\":\"\(path)\"}}\n".utf8))
            }
            #expect(peer.eof())
        }
        if lateHandle {
            try lab.listen("helpers/late.sock") { peer in
                let eof = try peer.read(5)
                #expect(eof == Data([6,0,0,0,0]))
                #expect(peer.eof())
            }
        }
        let shell = TerminalTransport(mode: .shell, vmID: "lab", state: lab.state)
        let run = Task {
            defer { received.continuation.finish() }
            return try await shell.run(columns: 80, rows: 24) { Issue.record("Sitzung nach Fensterschluss") }
                output: { _ in Issue.record("Ausgabe nach Fensterschluss") }
        }
        for await _ in received.stream { break }
        shell.close()
        releaseReply.signal()
        _ = await run.result
        await lab.done()
    }
}
