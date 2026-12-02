// Compile with swiftc -warnings-as-errors. Run with APP, M0 LAB and repository root.
import AppKit
import ApplicationServices

struct CheckFailure: LocalizedError {
    let line: String
    init(_ line: String) { self.line = line }
    var errorDescription: String? { line }
}

func attr(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    AXUIElementCopyAttributeValue(node, key as CFString, &result)
    return result
}

func tree(_ root: AXUIElement, _ matches: (AXUIElement) -> Bool) -> AXUIElement? {
    var queue = [root]
    var seen = Set<AXUIElement>()
    while let node = queue.popLast() {
        guard seen.insert(node).inserted else { continue }
        if matches(node) { return node }
        queue.append(contentsOf: (attr(node, kAXChildrenAttribute) as? [AXUIElement] ?? []).reversed())
    }
    return nil
}

func wait<T>(_ message: String, _ match: () -> T?) throws -> T {
    let until = ProcessInfo.processInfo.systemUptime + 12
    repeat {
        if let result = autoreleasepool(invoking: match) { return result }
        Thread.sleep(forTimeInterval: 0.06)
    } while ProcessInfo.processInfo.systemUptime < until
    throw CheckFailure("Timeout: " + message)
}

func strings(_ node: AXUIElement) -> [String] {
    [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].compactMap { attr(node, $0) as? String }
}

func frame(_ node: AXUIElement) throws -> CGRect {
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard let p = attr(node, kAXPositionAttribute), let s = attr(node, kAXSizeAttribute),
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
          AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size),
          size.width > 0, size.height > 0 else { throw CheckFailure("Missing AX geometry") }
    return CGRect(origin: origin, size: size)
}

/// Only AX actions on descendants of the newly launched app. No keyboard or mouse events.
func checkWindow(_ process: Process, projects: [String], folders: [URL]) throws {
    let root = AXUIElementCreateApplication(process.processIdentifier)
    let win = try wait("project window") { (attr(root, kAXWindowsAttribute) as? [AXUIElement])?.first }
    func element(_ key: String, _ role: String? = nil) throws -> AXUIElement {
        try wait(key) {
            tree(win) { node in
                (role == nil || attr(node, kAXRoleAttribute) as? String == role) &&
                    (attr(node, kAXIdentifierAttribute) as? String == key || strings(node).contains(key))
            }
        }
    }
    func press(_ key: String, _ role: String = "AXButton") throws {
        print("AX", key)
        let target = try element(key, role)
        guard AXUIElementPerformAction(target, kAXPressAction as CFString) == .success else {
            throw CheckFailure("Could not press " + key)
        }
    }
    func visible(_ text: String) throws {
        _ = try wait("visible " + text) {
            guard let canvas = try? element("Topologie-Canvas", "AXGroup"),
                  let item = tree(canvas, { strings($0).contains(text) }),
                  let box = try? frame(item), let viewport = try? frame(canvas),
                  viewport.intersects(box), box.width > 1, box.height > 1 else { return nil as Bool? }
            return true
        }
    }
    func status(_ text: String) throws {
        _ = try wait(text) { tree(win) { node in strings(node).contains { $0.contains(text) } } }
    }
    func tab(_ name: String) throws { try press(name, "AXRadioButton") }
    func open(_ index: Int) throws {
        try press("workspace.project." + projects[index])
        try tab("Topologie")
    }
    let fm = FileManager.default
    let yaml = folders[0].appendingPathComponent("hypernetwork.config.yaml")
    let layoutDirectory = folders[0].appendingPathComponent(".vzctl")
    let layout = layoutDirectory.appendingPathComponent("diagram.json")
    let secondYAML = folders[1].appendingPathComponent("hypernetwork.config.yaml")
    let otherBefore = try Data(contentsOf: secondYAML)
    let originalLayout = try Data(contentsOf: layout)
    let originalYAML = try Data(contentsOf: yaml)

    try open(0)
    for _ in 0..<2 {
        try visible("10.80.1.0/24")
        try visible("Host: web")
        try visible("via router")
        try tab("Virtuelle Maschinen")
        try tab("Topologie")
    }
    for minimized in [true, false] {
        let flag = NSNumber(value: minimized)
        guard AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, flag) == .success else {
            throw CheckFailure("Could not minimize/restore the test window")
        }
        _ = try wait("window visibility") { (attr(win, kAXMinimizedAttribute) as? Bool) == minimized ? true : nil }
    }
    try visible("Router: router")
    try press("10.80.1.0/24", "AXStaticText")
    try press("Löschen") // first firewall rule
    try press("Abbrechen")
    _ = try element("5432", "AXTextField")
    try press("Regel +")
    try press("workspace.project." + projects[1])
    try press("Abbrechen")
    try press("Regeln übernehmen")
    try press("Netzwerk")
    _ = try element("Speichern*", "AXButton")
    try press("workspace.project." + projects[1])
    try press("Abbrechen")

    // Fail the real atomic renames, first for YAML, then for the sidecar only.
    func lock(_ folder: URL, check: () throws -> Void) throws {
        let permissions = try fm.attributesOfItem(atPath: folder.path)[.posixPermissions]!
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder.path) }
        try check()
    }
    try lock(folders[0]) {
        try press("Speichern*")
        try status("hypernetwork.config.yaml konnte nicht gespeichert werden")
        guard try Data(contentsOf: yaml) == originalYAML, try Data(contentsOf: layout) == originalLayout
        else { throw CheckFailure("Failed config PUT changed files") }
    }
    try lock(layoutDirectory) {
        try press("Speichern*")
        try status("YAML gespeichert. Das Layout konnte nicht gespeichert werden.")
        guard try Data(contentsOf: yaml) != originalYAML, try Data(contentsOf: layout) == originalLayout
        else { throw CheckFailure("Partial save did not match reported state") }
    }
    try press("Speichern*")
    try status("Gespeichert und validiert.")
    let savedYAML = try String(contentsOf: yaml, encoding: .utf8)
    let savedLayout = try Data(contentsOf: layout)
    guard savedYAML.contains("# hand-edited topology"), savedYAML.contains("onRotate: reinject # preserve CA"),
          savedYAML.contains("10.110.0.0/24"), savedLayout != originalLayout,
          try Data(contentsOf: secondYAML) == otherBefore else { throw CheckFailure("Wrong saved project") }
    try tab("Virtuelle Maschinen")
    try tab("Topologie")
    try visible("10.110.0.0/24")
    try press("10.80.1.0/24", "AXStaticText")
    _ = try element("#3", "AXStaticText")
    try press("Speichern")
    try status("Gespeichert und validiert.")
    guard try Data(contentsOf: layout) == savedLayout else { throw CheckFailure("Layout changed after reopening") }

    try open(1)
    try visible("Host: web")
    try press("Host")
    try press("Speichern*")
    try status("CLI-Validate meldet Fehler")
    let secondSaved = try String(contentsOf: secondYAML, encoding: .utf8)
    guard secondSaved.contains("x-future-setting: unchanged # preserve me"), Data(secondSaved.utf8) != otherBefore
    else { throw CheckFailure("Unknown YAML field was lost") }
    try press("Host")
    try press("workspace.project." + projects[0])
    try press("Verwerfen")
    try tab("Topologie")
    try visible("10.110.0.0/24")
    guard try Data(contentsOf: secondYAML) == Data(secondSaved.utf8) else { throw CheckFailure("Discard wrote files") }

    let secondLayout = folders[1].appendingPathComponent(".vzctl/diagram.json")
    let valid = try Data(contentsOf: secondLayout)
    let damaged = Data(#"{"schemaVersion": 99}"#.utf8)
    try damaged.write(to: secondLayout)
    try open(1)
    try status(".vzctl/diagram.json ist beschädigt")
    guard try Data(contentsOf: secondLayout) == damaged else { throw CheckFailure("Damaged layout overwritten") }
    try valid.write(to: secondLayout)
    try press("Erneut laden")
    try visible("Host: web")
    print("Two scoped projects, visible graphs and edges, policy, palette, discard/cancel, partial PUTs, retry, layout, validation: OK")
}

func run() throws {
    guard CommandLine.arguments.count == 4, AXIsProcessTrusted() else {
        throw CheckFailure("usage: check-topology APP LAB REPO (requires Accessibility)")
    }
    let bundle = Bundle(url: URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL)
    let lab = URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath()
    let repo = URL(fileURLWithPath: CommandLine.arguments[3])
    let marker = try String(contentsOf: lab.appendingPathComponent(".vzctl-native-app-lab"), encoding: .utf8)
    guard bundle?.bundleIdentifier == "dev.vzctl.ui.native-beta", let binary = bundle?.executableURL,
          lab.deletingLastPathComponent().path == URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().path, lab.lastPathComponent.hasPrefix("vzn-"),
          URL(fileURLWithPath: marker.trimmingCharacters(in: .whitespacesAndNewlines)).resolvingSymlinksInPath() == lab
    else { throw CheckFailure("Expected native beta and private M0 lab") }
    let fm = FileManager.default
    let key = "topology-" + UUID().uuidString.lowercased()
    let ids = [key + "-a", key + "-b"]
    let folders = ids.map { lab.appendingPathComponent("project/" + $0) }
    try fm.copyItem(at: repo.appendingPathComponent("examples/edge-dmz"), to: folders[0])
    try fm.createDirectory(at: folders[1], withIntermediateDirectories: false)
    let first = folders[0].appendingPathComponent("hypernetwork.config.yaml")
    let a = try String(contentsOf: first, encoding: .utf8)
    try ("# hand-edited topology\n" + a.replacingOccurrences(of: "onRotate: reinject", with: "onRotate: reinject # preserve CA"))
        .write(to: first, atomically: true, encoding: .utf8)
    let fixture = repo.appendingPathComponent("crates/vzctl/tests/fixtures/validate/valid-data-sources-loopback.yaml")
    let b = try String(contentsOf: fixture, encoding: .utf8)
    try b.replacingOccurrences(of: "    web:\n", with: "    web:\n      x-future-setting: unchanged # preserve me\n")
        .write(to: folders[1].appendingPathComponent("hypernetwork.config.yaml"), atomically: true, encoding: .utf8)
    let state = lab.appendingPathComponent("state").path
    for (id, folder) in zip(ids, folders) {
        let body = try JSONEncoder().encode(["path": folder.path, "id": id, "name": id])
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["-qfsS", "--noproxy", "*", "--unix-socket", state + "/api.sock",
                          "-H", "Content-Type: application/json", "--data", String(decoding: body, as: UTF8.self),
                          "http://localhost/v1/stacks"]
        curl.standardOutput = FileHandle.nullDevice
        try curl.run()
        curl.waitUntilExit()
        guard curl.terminationStatus == 0 else { throw CheckFailure("Could not register lab project") }
    }
    let process = Process()
    process.executableURL = binary
    process.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO", "-AppleLanguages", "(de)"]
    process.environment = ["PATH": "/usr/bin:/bin", "VZCTL_STATE_DIR": state, "VZCTL_API_LISTEN": "unix:" + state + "/api.sock"]
    let owned = try OwnedLabApp.start(process, executable: binary)
    defer { owned.closeAfterError() }
    try checkWindow(process, projects: ids, folders: folders)
    try owned.close()
}

@main private enum Runner {
    static func main() {
        do { try run() } catch {
            FileHandle.standardError.write(Data("check-topology: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
