// The journal fixture interrupts Apply. The lifecycle fixture simulates only Up.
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

    private static func append(_ line: Data, to audit: URL) throws {
        let fd = open(audit.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard fd >= 0 else { throw FixtureFailure("cannot open " + audit.lastPathComponent) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: line + Data([10]))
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
        let cli = lab.appendingPathComponent("lifecycle-cli")
        if FileManager.default.isExecutableFile(atPath: cli.path) {
            try lifecycle(args, state: state, lab: URL(fileURLWithPath: marker.trimmingCharacters(in: .newlines)), cli: cli)
            return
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
            try append(Data(mode.utf8), to: lab.appendingPathComponent("calls"))
            let holder = "lab:\(getpid())"
            var params: [String: Any] = ["stack_id": stackID, "holder": holder]
            if mode != "apply" {
                guard let flag = args.firstIndex(of: "--journal-id"), flag + 1 < args.count else {
                    throw FixtureFailure("expected the confirmed journal ID")
                }
                params["expected_journal_id"] = args[flag + 1]
            }
            if mode == "abort" {
                _ = try rpc(state, "stack.journal.abort", params)
                emit(["status": "ok"])
                return
            }
            params["mode"] = mode
            // Resume receives the real supervisor's changed-configuration error.
            params["desired_hash"] = mode == "resume" ? "changed" : "initial"
            let journal = try rpc(state, mode == "resume" ? "stack.journal.resume" : "stack.begin", params)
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
        case "down" where args.count == 7 && args[1] == "-C" && args.suffix(4) == ["--purge", "--dry-run", "--format", "json"]:
            let digest = String(repeating: "a", count: 64)
            let vm = "edge-dmz/fixture"
            emit(["apiVersion": "vzctl.dev/v1", "command": "down", "status": "ok", "exit_code": 0,
                  "dry_run": true, "summary": ["changed": false, "actions": 1], "executable": true,
                  "stack_id": stackID, "plan_id": digest, "config_revision": digest,
                  "actions": [["action": "delete", "kind": "vm", "name": vm, "owner": stackID,
                               "reason": "Lab VM", "vm_id": vm, "instance_id": "lab-only",
                               "path": state.appendingPathComponent("vms/" + vm).path]]])
        case "up", "down":
            try Data(args.joined(separator: " ").utf8).write(to: lab.appendingPathComponent("unexpected-call"))
            throw FixtureFailure("unexpected mutation: " + args.joined(separator: " "))
        default: emit([:])
        }
    }

    private static func lifecycle(_ args: [String], state: URL, lab: URL, cli: URL) throws {
        let project = lab.appendingPathComponent("project/cycle")
        let preview = ["down", "-C", project.path, "--purge", "--dry-run", "--format", "json"]
        if args == preview {
            // Read-only pass through to the real CLI, outside the mutation log.
        } else if let action = args.first, ["up", "down", "apply"].contains(action) {
            // Record argv as received, including rejected requests and duplicates.
            try append(JSONEncoder().encode(args), to: lab.appendingPathComponent("lifecycle-argv.jsonl"))
            let common = [action, "-C", project.path, "--format", "json", "--progress", "plain"]
            let confirmed = action == "down" && Array(args.dropLast()) == common + ["--purge", "--plan-id"]
                && args.last?.count == 64 && args.last?.allSatisfy(\.isHexDigit) == true
            guard (action == "up" || action == "down") && (args == common || confirmed) else {
                throw FixtureFailure("unexpected lifecycle arguments: " + args.description)
            }
            if action == "up" {
                // The driver owns this sleep process and checks its actual exit signal.
                let pidText = try String(contentsOf: lab.appendingPathComponent("stand-in.pid"), encoding: .utf8)
                guard let pid = Int32(pidText), pid > 1, kill(pid, 0) == 0 else { throw FixtureFailure("missing stand-in") }
                let bundle = state.appendingPathComponent("vms/cycle/web")
                let result = try rpc(state, "helper.hello", ["vm_id": "cycle/web", "pid": pid, "bundle": bundle.path, "state": "running"])
                guard result["ok"] as? Bool == true else { throw FixtureFailure("helper registration rejected") }
                emit(["status": "ok", "summary": ["message": "Simulated guest start"]])
                return
            }
        } else {
            let readCommands = [["stack", "status"], ["vm", "list"], ["diff"], ["dns", "status"], ["oidc", "status"], ["certs", "fingerprint"]]
            guard readCommands.contains(where: { args.starts(with: $0) }) else { emit([:]); return }
        }
        let worker = Process()
        worker.executableURL = cli
        worker.arguments = args
        try worker.run()
        worker.waitUntilExit()
        exit(worker.terminationStatus)
    }
}
