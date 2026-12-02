// M3 fixture for the M0 sandbox. Only journal RPCs reach the isolated supervisor.
import Darwin
import Foundation

private struct FixtureFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@main
struct OperationsWorker {
    static func main() {
        do { try run() }
        catch {
            emit(["status": "fail", "exit_code": 24, "summary": ["message": error.localizedDescription]])
            exit(24)
        }
    }

    private static func emit(_ json: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: json)
        FileHandle.standardOutput.write(data + Data([10]))
    }

    private static func rpc(_ state: URL, _ method: String, _ params: [String: Any]) throws -> [String: Any] {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FixtureFailure("socket") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        SocketIO.setReceiveTimeout(fd, seconds: 4)
        SocketIO.setNoSigPipe(fd)
        guard SocketIO.withUnixAddress(path: state.appendingPathComponent("vz.sock").path, {
            connect(fd, $0, $1)
        }) == 0 else { throw FixtureFailure("lab supervisor unavailable") }
        let request = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        try handle.write(contentsOf: request + Data([10]))
        var response = Data()
        while response.last != 10 {
            let chunk = handle.availableData
            guard !chunk.isEmpty, response.count < 65536 else { throw FixtureFailure("incomplete RPC response") }
            response.append(chunk)
        }
        let json = try JSONSerialization.jsonObject(with: response) as? [String: Any]
        guard let result = json?["result"] as? [String: Any] else {
            throw FixtureFailure((json?["error"] as? [String: Any])?["message"] as? String ?? "invalid RPC response")
        }
        return result
    }

    private static func run() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let raw = ProcessInfo.processInfo.environment["VZCTL_STATE_DIR"] else { throw FixtureFailure("missing lab") }
        let state = URL(fileURLWithPath: raw).resolvingSymlinksInPath()
        let lab = state.deletingLastPathComponent()
        let marker = try String(contentsOf: lab.appendingPathComponent(".vzctl-native-app-lab"), encoding: .utf8)
        guard state.lastPathComponent == "state", lab.deletingLastPathComponent().path == URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().path,
              lab.lastPathComponent.hasPrefix("vzn-"),
              URL(fileURLWithPath: marker.trimmingCharacters(in: .newlines)).resolvingSymlinksInPath().path == lab.path else {
            throw FixtureFailure("expected private M0 state")
        }
        let checkpoint = lab.appendingPathComponent("release-worker")
        let released = FileManager.default.fileExists(atPath: checkpoint.path)
        let stackID = "edge-dmz:lab"
        switch args.first {
        case "stack" where args.dropFirst().first == "status":
            emit(["summary": ["health": released ? "degraded" : "ok", "checks": released ? "evaluated" : "skipped"],
                  "warnings": released ? [["message": "Labordienst in fixture ist eingeschränkt"]] : [],
                  "stack": ["project": "edge-dmz", "oidc": ["enabled": false]],
                  "vms": [["name": "fixture", "id": "edge-dmz/fixture", "state": released ? "running" : "stopped"]]])
            if released { exit(1) }
        case "diff":
            emit(["stack_id": stackID, "actions": [["action": "start", "kind": "vm", "name": "fixture",
                                                    "breaking": false, "reason": "VM is stopped"]]])
        case "apply":
            guard let index = args.firstIndex(of: "-C"), index + 1 < args.count,
                  URL(fileURLWithPath: args[index + 1]).resolvingSymlinksInPath().path == lab.appendingPathComponent("project/edge-dmz").path else {
                throw FixtureFailure("unexpected fixture target")
            }
            let mode = args.contains("--resume") ? "resume" : args.contains("--abort") ? "abort" : "apply"
            let audit = lab.appendingPathComponent("calls")
            let fd = open(audit.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
            guard fd >= 0 else { throw FixtureFailure("missing audit file") }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try file.write(contentsOf: Data((mode + "\n").utf8))
            let holder = "lab:\(getpid())"
            var params: [String: Any] = ["stack_id": stackID, "holder": holder]
            if mode == "abort" {
                _ = try rpc(state, "stack.abort", params)
                emit(["status": "ok"])
                return
            }
            params["mode"] = mode
            // Resume receives the real supervisor's changed-configuration error.
            params["desired_hash"] = mode == "resume" ? "changed" : "initial"
            let journal = try rpc(state, "stack.begin", params)
            params["id"] = journal["id"]
            FileHandle.standardError.write(Data("Lab-Worker gestartet\nLab-Phase 25%\n".utf8))
            for _ in 0..<600 where !FileManager.default.fileExists(atPath: checkpoint.path) {
                Thread.sleep(forTimeInterval: 0.1)
            }
            params["step"] = "ensure_nets"
            params["status"] = "failed"
            params["error"] = "Lab-Worker unterbrochen"
            _ = try rpc(state, "stack.step", params)
            throw FixtureFailure("Lab-Worker unterbrochen")
        case "up", "down":
            try Data(args.joined(separator: " ").utf8).write(to: lab.appendingPathComponent("unexpected-call"))
            throw FixtureFailure("unexpected mutation: " + args.joined(separator: " "))
        default: emit([:])
        }
    }
}
