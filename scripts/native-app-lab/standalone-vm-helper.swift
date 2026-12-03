// A process-only guest for the M0 synthetic RAW. The real supervisor launches
// this executable, checks its PID/lock, signals it and publishes its exit.
import Darwin
import Foundation

private struct FixtureError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

@main private struct StandaloneVMHelper {
    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data("Standalone VM fixture: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func run() throws {
        guard let raw = ProcessInfo.processInfo.environment["VZCTL_STATE_DIR"] else { throw FixtureError("missing private state") }
        let state = URL(fileURLWithPath: raw).resolvingSymlinksInPath()
        let lab = state.deletingLastPathComponent()
        let marker = try String(contentsOf: lab.appending(path: ".vzctl-native-app-lab"), encoding: .utf8)
        let args = Array(CommandLine.arguments.dropFirst())
        guard lab.deletingLastPathComponent().path == URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().path,
              lab.lastPathComponent.hasPrefix("vzn-"),
              URL(fileURLWithPath: marker.trimmingCharacters(in: .newlines)).resolvingSymlinksInPath().path == lab.path,
              state.lastPathComponent == "state", args.count == 7, args.prefix(4) == ["run", "--vm-id", "solo", "--bundle"],
              URL(fileURLWithPath: args[4]).resolvingSymlinksInPath().path == state.appending(path: "vms/solo").path,
              args[5] == "--supervisor-sock",
              URL(fileURLWithPath: args[6]).resolvingSymlinksInPath().path == state.appending(path: "vz.sock").path else {
            throw FixtureError("expected only the marked M0 lab and standalone VM solo")
        }

        let supervisor = getppid()
        let stopped = DispatchSemaphore(value: 0)
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        term.setEventHandler { stopped.signal() }
        term.activate()
        defer { term.cancel() }

        // The headless race test pauses the actual start RPC before helper lock/hello.
        let barrier = lab.appending(path: "start-barrier.sock")
        if FileManager.default.fileExists(atPath: barrier.path) {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw FixtureError("cannot open start barrier") }
            defer { close(fd) }
            SocketIO.setReceiveTimeout(fd, seconds: 4)
            var reply: UInt8 = 0
            guard SocketIO.withUnixAddress(path: barrier.path, { connect(fd, $0, $1) }) == 0,
                  read(fd, &reply, 1) == 1, reply == 49 else { throw FixtureError("start barrier failed") }
        }
        let pid = Data("\(getpid())\n".utf8)
        let lock = state.appending(path: "helpers/" + StateFileName.component("solo") + ".lock")
        let fd = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw FixtureError("cannot open helper lock") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, ftruncate(fd, 0) == 0, SocketIO.writeAll(pid, to: fd) else {
            throw FixtureError("cannot claim solo helper lock")
        }
        // A second launch in the same test is an error, even with the same ID.
        let token = URL(fileURLWithPath: args[4]).appending(path: "agent.token")
        let originalToken = try Data(contentsOf: token)
        try pid.write(to: lab.appending(path: "solo.started"), options: .withoutOverwriting)
        try announce(bundle: args[4], socketPath: args[6])
        while stopped.wait(timeout: .now() + 1) == .timedOut {
            guard getppid() == supervisor, supervisor > 1 else { throw FixtureError("lab supervisor exited") }
        }
        guard try Data(contentsOf: token) == originalToken else { throw FixtureError("bundle changed before SIGTERM") }
        try pid.write(to: lab.appending(path: "solo.sigterm"), options: .withoutOverwriting)
    }

    private static func announce(bundle: String, socketPath: String) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FixtureError("cannot open supervisor socket") }
        defer { close(fd) }
        SocketIO.setNoSigPipe(fd)
        SocketIO.setReceiveTimeout(fd, seconds: 4)
        guard SocketIO.withUnixAddress(path: socketPath, { connect(fd, $0, $1) }) == 0 else {
            throw FixtureError("cannot reach lab supervisor")
        }
        let params: [String: Any] = ["vm_id": "solo", "bundle": bundle, "pid": getpid(), "state": "running"]
        let hello = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "helper.hello", "params": params])
        guard SocketIO.writeAll(hello + Data([10]), to: fd) else { throw FixtureError("cannot send helper.hello") }
        var response = Data(), byte: UInt8 = 0
        while response.count < 4096 && read(fd, &byte, 1) == 1 {
            if byte == 10 { break }
            response.append(byte)
        }
        let reply = try JSONSerialization.jsonObject(with: response) as? [String: Any]
        guard (reply?["result"] as? [String: Bool])?["ok"] == true else { throw FixtureError("helper.hello rejected") }
    }
}
