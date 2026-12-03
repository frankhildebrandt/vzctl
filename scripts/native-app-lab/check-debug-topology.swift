// Compile with owned-app.swift and run with the signed native beta bundle path.
import AppKit
import ApplicationServices

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func command(_ executable: URL, _ args: [String]) throws -> String {
    let process = Process()
    process.executableURL = executable
    process.arguments = args
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw Failure(executable.lastPathComponent + " " + args.joined(separator: " ")) }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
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

func check(_ bundle: URL, lab: URL) throws {
    let folder = lab.appendingPathComponent("project/edge-dmz")
    let files = ["hypernetwork.config.yaml", ".vzctl/diagram.json"].map { folder.appendingPathComponent($0) }
    let before = try files.map { try Data(contentsOf: $0) }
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
    try press("workspace.project.edge-dmz")
    for _ in 0..<2 {
        try press("nav.debug")
        _ = try wait("debug sources loaded") {
            find(window) { !Set(labels($0)).isDisjoint(with: ["Keine Debugquellen konfiguriert.", "No debug sources configured."]) }
        }
        try press("workspace.topology-nav")
        _ = try wait("network, host and route visible inside the topology canvas") {
            guard let canvas = find(window, { !Set(labels($0)).isDisjoint(with: ["Topologie-Canvas", "Topology canvas"]) }),
                  let viewport = frame(canvas) else { return nil as Bool? }
            let texts = ["10.80.1.0/24", "Host: web", "via router"]
            for text in texts {
                guard let item = find(canvas, { node in
                    labels(node).contains { $0.replacingOccurrences(of: "\u{a0}", with: " ") == text }
                }),
                      let bounds = frame(item), bounds.intersects(viewport) else { return nil }
            }
            return true
        }
    }
    guard try files.map({ try Data(contentsOf: $0) }) == before else { throw Failure("Project files changed during navigation") }
    print("edge-dmz: Debug → Topologie twice; visible subnet, host and route; unchanged YAML and layout.")
    try owned.close()
}

func run() throws {
    guard CommandLine.arguments.count == 2, AXIsProcessTrusted() else {
        throw Failure("Supply the signed app and allow macOS Accessibility for the runner.")
    }
    let script = URL(fileURLWithPath: #filePath).standardizedFileURL.deletingLastPathComponent().appendingPathComponent("lab.sh")
    let lab = try command(script, ["create"])
    do {
        _ = try command(script, ["start", lab])
        try check(URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL, lab: URL(fileURLWithPath: lab))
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
