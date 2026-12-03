// Disposable CLI worker for the real supervisor's resource-window acceptance test.
import Darwin
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard let statePath = ProcessInfo.processInfo.environment["VZCTL_STATE_DIR"] else { fail("missing laboratory") }
let state = URL(fileURLWithPath: statePath).resolvingSymlinksInPath()
let lab = state.deletingLastPathComponent()
let marker = lab.appendingPathComponent(".vzctl-native-app-lab")
guard state.lastPathComponent == "state", lab.lastPathComponent.hasPrefix("vzn-"),
      lab.deletingLastPathComponent().path == URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().path,
      let marked = try? String(contentsOf: marker, encoding: .utf8),
      URL(fileURLWithPath: marked.trimmingCharacters(in: .whitespacesAndNewlines)).resolvingSymlinksInPath().path == lab.path
else { fail("expected private M0 laboratory") }

let args = Array(CommandLine.arguments.dropFirst())
let operation = args.prefix(2).joined(separator: " ")
let projects = ["edge-dmz", "edge-alt"]

func value(after flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else { return nil }
    return args[i + 1]
}

func emit(_ fields: [String: Any] = [:]) throws {
    var result: [String: Any] = ["status": "ok", "exit_code": 0, "command": operation]
    for (key, value) in fields { result[key] = value }
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result))
}

func record(_ label: String) throws {
    // O_APPEND makes independently launched workers countable even on duplicate requests.
    let fd = open(lab.appendingPathComponent("actions").path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
    guard fd >= 0 else { fail("cannot record fixture action") }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try file.write(contentsOf: Data((label + "\n").utf8))
    try file.close()
}

func docker() throws {
    guard let project = value(after: "--project"), projects.contains(project) else { fail("unknown project") }
    let id = project == "edge-dmz" ? "a11111111111" : "b22222222222"
    if project == "edge-alt" && FileManager.default.fileExists(atPath: lab.appendingPathComponent("edge-alt-inactive").path) {
        try record("unexpected Docker request on inactive host")
        fail("Docker fixture is stopped")
    }
    let path = lab.appendingPathComponent("started-" + id)
    let running = FileManager.default.fileExists(atPath: path.path)
    let row = ["id": id, "names": project + "-app", "image": "fixture/echo:local",
               "state": running ? "running" : "exited", "status": running ? "Up" : "Exited",
               "ports": "", "command": "/fixture", "ip": ""]
    switch operation {
    case "docker ps":
        try emit(["summary": ["containers": [row]]])
    case "docker inspect" where args.contains(id):
        try emit(["summary": ["inspect": ["Id": id, "Name": project + "-app",
                                        "State": ["Status": row["state"]!], "fixture": "inspect-" + project]]])
    case "docker start" where args.contains(id):
        try record("docker.start " + project + " " + id)
        try Data().write(to: path)
        try emit()
    default: fail("unexpected Docker mutation")
    }
}

func images() throws {
    let sealed = lab.appendingPathComponent("sealed.fixture")
    switch operation {
    case "image list":
        let generation = try String(contentsOf: sealed, encoding: .utf8)
        let tag: [String: Any] = ["tag": "v1", "baked": true, "sealed": true,
                                  "agent_version": generation, "path": sealed.path]
        let image: [String: Any] = ["alias": "ubuntu", "canonical_alias": "ubuntu", "aliases": ["ubuntu"],
                                    "distribution": "Ubuntu", "release": "24.04", "architecture": "arm64",
                                    "path": sealed.path, "baked": true, "sealed": true, "tags": [tag]]
        try emit(["summary": ["host_agent_version": "fixture-new", "images_dir": lab.path],
                  "catalog": [["alias": "ubuntu", "aliases": ["ubuntu"], "distribution": "Ubuntu", "release": "24.04"]],
                  "images": [image]])
    case "image rebake" where args == ["image", "rebake", "ubuntu", "--tag", "v1", "--format", "json"]:
        try record("image.rebake ubuntu v1")
        FileHandle.standardError.write(Data("fixture: bake ubuntu v1\n[builder-serial] fixture preparing\n".utf8))
        let deadline = ProcessInfo.processInfo.systemUptime + 60
        while !FileManager.default.fileExists(atPath: lab.appendingPathComponent("finish-job").path) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { fail("fixture timed out") }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let next = lab.appendingPathComponent("next.fixture")
        try Data("fixture-new".utf8).write(to: next)
        guard rename(next.path, sealed.path) == 0 else { fail("unable to publish sealed fixture") }
        FileHandle.standardError.write(Data("[builder-serial] fixture sealed\n".utf8))
        try emit()
    default: fail("unexpected image operation")
    }
}

do {
    switch args.first {
    case "docker": try docker()
    case "image": try images()
    case "vm" where args == ["vm", "list", "--format", "json"]:
        let inactive = FileManager.default.fileExists(atPath: lab.appendingPathComponent("edge-alt-inactive").path)
        let vms: [[String: Any]] = projects.map { project in
            ["id": project + "/docker", "roles": ["docker"], "state": inactive && project == "edge-alt" ? "stopped" : "running"]
        }
        try emit(["vms": vms])
    case "stack" where operation == "stack status", "dns" where operation == "dns status",
         "certs" where operation == "certs fingerprint", "oidc" where operation == "oidc status", "diff":
        // Supply empty read-only sections; RestStatusBundle reads the real project YAML for its namespace.
        try emit()
    default: fail("unhandled laboratory command: " + operation)
    }
} catch { fail(error.localizedDescription) }
