// Compile with owned-app.swift. Pass the signed native beta bundle or --probe for REST/files only.
import AppKit
import ApplicationServices

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func command(_ executable: URL, _ args: [String]) throws -> Data {
    let process = Process()
    process.executableURL = executable
    process.arguments = args
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw Failure(executable.lastPathComponent + " " + args.joined(separator: " ")) }
    return data
}

func attr(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
    return value
}

func find(_ root: AXUIElement, _ matches: (AXUIElement) -> Bool) -> AXUIElement? {
    var pending = [root]
    var seen = Set<AXUIElement>()
    while let node = pending.popLast() {
        guard seen.insert(node).inserted else { continue }
        if matches(node) { return node }
        pending.append(contentsOf: attr(node, kAXChildrenAttribute) as? [AXUIElement] ?? [])
    }
    return nil
}

func labels(_ node: AXUIElement) -> [String] {
    [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].compactMap { attr(node, $0) as? String }
}

func wait<T>(_ name: String, _ match: () -> T?) throws -> T {
    let until = ProcessInfo.processInfo.systemUptime + 12
    repeat {
        if let result = autoreleasepool(invoking: match) { return result }
        Thread.sleep(forTimeInterval: 0.06)
    } while ProcessInfo.processInfo.systemUptime < until
    throw Failure("UI timeout: " + name)
}

func frame(_ node: AXUIElement) -> CGRect? {
    var point = CGPoint.zero
    var size = CGSize.zero
    guard let pos = attr(node, kAXPositionAttribute), CFGetTypeID(pos) == AXValueGetTypeID(),
          let dim = attr(node, kAXSizeAttribute), CFGetTypeID(dim) == AXValueGetTypeID(),
          AXValueGetValue(pos as! AXValue, .cgPoint, &point), AXValueGetValue(dim as! AXValue, .cgSize, &size),
          size.width > 1, size.height > 1 else { return nil }
    return CGRect(origin: point, size: size)
}

enum Project: String, CaseIterable {
    case edge = "edge-dmz", loopback

    var visibleLabels: [String] {
        switch self {
        case .edge: ["10.80.1.0/24", "Host: web", "via router"]
        case .loopback: ["10.90.0.0/24", "Host: web", "● lan 10.90.0.10"]
        }
    }

    func directory(_ lab: URL) -> URL { lab.appendingPathComponent("project/" + rawValue) }

    struct Files: Equatable {
        let yaml: Data
        let diagram: Data?
    }

    func snapshot(_ lab: URL) throws -> Files {
        let folder = directory(lab)
        let yaml = try Data(contentsOf: folder.appendingPathComponent("hypernetwork.config.yaml"))
        let diagram: Data?
        do { diagram = try Data(contentsOf: folder.appendingPathComponent(".vzctl/diagram.json")) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { diagram = nil }
        return Files(yaml: yaml, diagram: diagram)
    }
}

func prepare(_ lab: URL, repo: URL) throws -> [Project.Files] {
    let second = Project.loopback.directory(lab)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
    let fixture = repo.appendingPathComponent("crates/vzctl/tests/fixtures/validate/valid-data-sources-loopback.yaml")
    try FileManager.default.copyItem(at: fixture, to: second.appendingPathComponent("hypernetwork.config.yaml"))

    func rest(_ path: String, _ arguments: [String] = []) throws -> Data {
        try command(URL(fileURLWithPath: "/usr/bin/curl"), [
            "-qfsS", "--noproxy", "*", "--max-time", "5", "--unix-socket", lab.appendingPathComponent("state/api.sock").path,
            "http://localhost/v1/stacks" + path,
        ] + arguments)
    }
    let body = try JSONEncoder().encode(["path": second.path, "id": Project.loopback.rawValue, "name": Project.loopback.rawValue])
    _ = try rest("", ["-H", "Content-Type: application/json", "--data", String(decoding: body, as: UTF8.self)])
    return try Project.allCases.map { project in
        let files = try project.snapshot(lab)
        let prefix = "/" + project.rawValue
        guard try rest(prefix + "/config") == files.yaml else { throw Failure("Wrong YAML for " + project.rawValue) }
        let debug = try JSONSerialization.jsonObject(with: rest(prefix + "/debug/sources")) as? [String: Any]
        guard let sources = (debug?["sources"] as? [String: Any])?["dataSources"] as? [String: Any],
              Set(sources.keys) == (project == .edge ? [] : ["postgres", "mysql", "nats"]) else {
            throw Failure("Wrong debug sources for " + project.rawValue)
        }
        switch project {
        case .edge:
            guard let diagram = files.diagram, try rest(prefix + "/diagram") == diagram else {
                throw Failure("Missing edge-dmz layout")
            }
        case .loopback:
            guard files.diagram == nil else { throw Failure("Expected loopback to start without an optional layout") }
        }
        return files
    }
}

func check(_ bundle: URL, lab: URL) throws {
    let state = lab.appendingPathComponent("state").path
    guard let info = Bundle(url: bundle), info.bundleIdentifier == "dev.vzctl.ui.native-beta",
          let binary = info.executableURL else { throw Failure("Expected the native beta bundle") }
    _ = try command(URL(fileURLWithPath: "/usr/bin/codesign"), ["--verify", "--strict", bundle.path])
    let process = Process()
    process.executableURL = binary
    process.environment = ["PATH": "/usr/bin:/bin", "VZCTL_STATE_DIR": state, "VZCTL_API_LISTEN": "unix:" + state + "/api.sock"]
    process.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
    let owned = try OwnedLabApp.start(process, executable: binary)
    defer { owned.closeAfterError() }
    let app = AXUIElementCreateApplication(process.processIdentifier)
    let window = try wait("private window") { (attr(app, kAXWindowsAttribute) as? [AXUIElement])?.first }
    func press(_ id: String) throws {
        let button = try wait(id) { find(window) { attr($0, kAXIdentifierAttribute) as? String == id } }
        guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else { throw Failure("AXPress " + id) }
    }
    for project in Project.allCases {
        try press("workspace.project." + project.rawValue)
        for pass in 1...2 {
            try press("nav.debug")
            _ = try wait("debug sources loaded for " + project.rawValue) {
                switch project {
                case .edge:
                    find(window) { !Set(labels($0)).isDisjoint(with: ["Keine Debugquellen konfiguriert.", "No debug sources configured."]) }
                case .loopback:
                    find(window) { attr($0, kAXIdentifierAttribute) as? String == "debug.sql" }
                }
            }
            try press("workspace.topology-nav")
            _ = try wait("visible topology for " + project.rawValue + " on pass " + String(pass)) {
                guard let canvas = find(window, { !Set(labels($0)).isDisjoint(with: ["Topologie-Canvas", "Topology canvas"]) }),
                      let viewport = frame(canvas) else { return nil as Bool? }
                func contains(_ node: AXUIElement, _ text: String) -> Bool {
                    labels(node).contains { $0.replacingOccurrences(of: "\u{a0}", with: " ") == text }
                }
                // The two fixtures share 'Host: web' and the LAN prefix. Reject
                // the previous project's DMZ even if it is outside the viewport.
                if project == .loopback, find(canvas, { contains($0, "10.80.1.0/24") }) != nil { return nil }
                for text in project.visibleLabels {
                    guard find(canvas, { node in
                        contains(node, text) && frame(node).map { viewport.intersects($0) } == true
                    }) != nil else { return nil }
                }
                return true
            }
        }
        print(project.rawValue + ": Debug → Topologie twice; visible " + project.visibleLabels.joined(separator: ", "))
    }
    try owned.close()
}

func run() throws {
    guard CommandLine.arguments.count == 2 else { throw Failure("Supply the signed app or --probe") }
    let argument = CommandLine.arguments[1]
    guard argument == "--probe" || AXIsProcessTrusted() else { throw Failure("Allow macOS Accessibility for the window test") }
    let scripts = URL(fileURLWithPath: #filePath).standardizedFileURL.deletingLastPathComponent()
    let script = scripts.appendingPathComponent("lab.sh")
    let lab = String(decoding: try command(script, ["create"]), as: UTF8.self).trimmingCharacters(in: .newlines)
    let folder = URL(fileURLWithPath: lab, isDirectory: true)
    do {
        _ = try command(script, ["start", lab])
        let before = try prepare(folder, repo: scripts.deletingLastPathComponent().deletingLastPathComponent())
        if argument != "--probe" { try check(URL(fileURLWithPath: argument).standardizedFileURL, lab: folder) }
        guard try Project.allCases.map({ try $0.snapshot(folder) }) == before else { throw Failure("Project YAML or layout changed") }
        print("Verified both registered projects, debug sources, unchanged YAML and present/absent layout.")
    } catch {
        _ = try command(script, ["destroy", lab])
        throw error
    }
    _ = try command(script, ["destroy", lab])
}

@main private enum Runner {
    static func main() {
        do { try run() } catch {
            FileHandle.standardError.write(Data(("check-debug-topology: " + error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
