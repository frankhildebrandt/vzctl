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

/// The arguments without global options, which may stand before the verb.
func words(_ args: [String]) -> [String] {
    var rest = args[...], words: [String] = []
    while let word = rest.popFirst() {
        switch word {
        case "--project", "--format": rest = rest.dropFirst()
        case "--no-start": continue
        default: words.append(word)
        }
    }
    return words
}

let args = Array(CommandLine.arguments.dropFirst())
// The supervisor keeps this one running and closes its stdin to end it.
if args == ["docker", "default", "serve"] {
    _ = try? FileHandle.standardInput.readToEnd()
    exit(0)
}
let operation = words(args).prefix(2).joined(separator: " ")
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

struct CreatedContainer: Codable {
    let name, image, env: String
    var state = "running"
    var starts = 1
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
    // Docker run returns a full ID; docker ps and subsequent actions use its short ID.
    let short = "c0ffee123456"
    let full = short + String(repeating: "a", count: 52)
    let file = lab.appendingPathComponent(project + "-container.json")
    let created = FileManager.default.fileExists(atPath: file.path)
    let container = created ? try JSONDecoder().decode(CreatedContainer.self, from: Data(contentsOf: file)) : nil
    func save(_ container: CreatedContainer) throws {
        // Stage in the lab: Foundation's default replacement directory is outside the worker sandbox.
        let next = lab.appendingPathComponent(UUID().uuidString)
        try JSONEncoder().encode(container).write(to: next)
        guard rename(next.path, file.path) == 0 else { fail("cannot publish container fixture") }
    }
    switch operation {
    case "docker ps":
        var rows = [row]
        if let container {
            let up = container.state == "running"
            rows.append(["id": short, "names": container.name, "image": container.image,
                         "state": container.state, "status": up ? "Up" : "Exited",
                         "ports": up ? "127.0.0.1:8080->80/tcp" : "", "ip": up ? "172.17.0.3" : ""])
        }
        try emit(["summary": ["containers": rows]])
    case "docker inspect" where args.contains(id):
        try emit(["summary": ["inspect": ["Id": id, "Name": project + "-app",
                                        "State": ["Status": row["state"]!], "fixture": "inspect-" + project]]])
    case "docker logs":
        try emit(["summary": ["logs": "fixture-log-" + project]])
    case "docker start" where args.contains(id):
        try Data().write(to: path)
        try emit()
    case "docker run":
        guard !created, project == "edge-dmz", let name = value(after: "--name"), let env = value(after: "--env"),
              let image = value(after: "--image"), value(after: "-p") == "127.0.0.1:8080:80" else {
            fail("unexpected run options or duplicate run")
        }
        try save(CreatedContainer(name: name, image: image, env: env))
        try emit(["summary": ["container_id": full]])
    case "docker inspect" where args.contains(short):
        guard let container else { fail("missing run fixture") }
        let inspect: [String: Any] = [
            "Id": full, "Name": "/" + container.name,
            "State": ["Status": container.state, "StartedAt": "2026-01-01T00:00:0\(container.starts)Z"],
            "Config": ["Image": container.image, "Env": [container.env]],
            "HostConfig": ["PortBindings": ["80/tcp": [["HostIp": "127.0.0.1", "HostPort": "8080"]]]],
        ]
        try emit(["summary": ["inspect": inspect]])
    case "docker stop", "docker start", "docker restart":
        guard var container, args.contains(short), (operation == "docker start") == (container.state == "exited")
        else { fail("wrong container or initial state") }
        container.state = operation == "docker stop" ? "exited" : "running"
        if operation != "docker stop" { container.starts += 1 }
        try save(container)
        try emit()
    default: fail("unexpected Docker mutation")
    }
}

func images() throws {
    let sealed = lab.appendingPathComponent("sealed.fixture")
    let alias = "ubuntu-22.04"
    let tag = "lab-v2"
    let stages = ["pull", "bake", "seal"]
    func artifact(_ action: String) -> URL { lab.appendingPathComponent(action + ".fixture") }
    switch operation {
    case "image list":
        let generation = try String(contentsOf: sealed, encoding: .utf8)
        let originalPin: [String: Any] = ["tag": "v1", "baked": true, "sealed": true,
                                  "agent_version": generation, "path": sealed.path]
        let image: [String: Any] = ["alias": "ubuntu", "canonical_alias": "ubuntu", "aliases": ["ubuntu"],
                                    "distribution": "Ubuntu", "release": "24.04", "architecture": "arm64",
                                    "path": sealed.path, "baked": true, "sealed": true, "tags": [originalPin]]
        var rows = [image]
        if let latest = stages.last(where: { FileManager.default.fileExists(atPath: artifact($0).path) }) {
            let baked = latest != "pull", sealed = latest == "seal", path = artifact(latest).path
            let pin: [String: Any] = ["tag": tag, "baked": baked, "sealed": sealed,
                                      "path": path, "agent_version": "fixture-new"]
            rows.append(["alias": alias, "architecture": "arm64", "path": path, "baked": baked,
                         "sealed": sealed, "tags": baked ? [pin] : []])
        }
        try emit(["summary": ["host_agent_version": "fixture-new", "images_dir": lab.path],
                  "catalog": [["alias": "ubuntu", "distribution": "Ubuntu", "release": "24.04"],
                              ["alias": alias, "distribution": "Ubuntu", "release": "22.04"]],
                  "images": rows])
    case "image pull", "image bake", "image seal":
        let action = args[1]
        let options = action == "pull" ? [] : ["--tag", tag]
        let index = stages.firstIndex(of: action)!
        guard args == ["image", action, alias] + options + ["--format", "json"],
              !FileManager.default.fileExists(atPath: artifact(action).path),
              stages.prefix(index).allSatisfy({ FileManager.default.fileExists(atPath: artifact($0).path) })
        else { fail("unexpected arguments or fixture image state") }
        let message = "fixture " + action + " " + alias + (action == "pull" ? "" : "@" + tag)
        try Data(message.utf8).write(to: artifact(action))
        FileHandle.standardError.write(Data((message + "\n").utf8))
        try emit()
    case "image rebake" where args == ["image", "rebake", "ubuntu", "--tag", "v1", "--format", "json"]:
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
    if args.first == "docker", !["docker ps", "docker inspect", "docker logs"].contains(operation) {
        try record(args.joined(separator: " "))
    } else if args.first == "image", operation != "image list" {
        try record(args.joined(separator: " "))
    }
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
