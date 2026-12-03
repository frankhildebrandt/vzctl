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
    func id(_ node: AXUIElement) -> String? { attr(node, kAXIdentifierAttribute) as? String }
    func element(_ key: String, _ role: String? = nil) throws -> AXUIElement {
        try wait(key) {
            tree(win) { node in
                (role == nil || attr(node, kAXRoleAttribute) as? String == role) &&
                    (id(node) == key || strings(node).contains(key)) &&
                    attr(node, kAXEnabledAttribute) as? Bool != false
            }
        }
    }
    func press(_ key: String, _ role: String? = nil, mayDismiss: Bool = false) throws {
        print("AX", key)
        let result = AXUIElementPerformAction(try element(key, role), kAXPressAction as CFString)
        // AppKit sometimes detaches a pressed sheet button before replying.
        if mayDismiss, [.attributeUnsupported, .cannotComplete, .invalidUIElement].contains(result) { return }
        guard result == .success else { throw CheckFailure("Could not press \(key) (\(result.rawValue))") }
    }
    func gone(_ key: String) throws {
        _ = try wait("dismissed " + key) { tree(win) { id($0) == key || strings($0).contains(key) } == nil ? true : nil }
    }
    /// Alerts and sheets
    func answer(_ key: String) throws {
        try press(key, kAXButtonRole, mayDismiss: true)
        try gone(key)
    }
    func visible(_ key: String, _ text: String) throws {
        _ = try wait("visible \(key) \(text)") {
            guard let map = tree(win, { id($0) == "topology.map" }),
                  let item = tree(map, { id($0) == key }), strings(item).contains(where: { $0.contains(text) }),
                  let box = try? frame(item), let viewport = try? frame(map),
                  viewport.intersects(box), box.width > 1, box.height > 1 else { return nil as Bool? }
            return true
        }
    }
    func status(_ text: String) throws {
        _ = try wait(text) { tree(win) { node in strings(node).contains { $0.contains(text) } } }
    }
    func rules(_ policy: String) -> Int {
        (0..<20).prefix { index in tree(win) { id($0) == "topology.rule.\(policy).\(index).delete" } != nil }.count
    }
    func rules(_ policy: String, _ count: Int) throws {
        _ = try wait("\(count) rules in \(policy)") { rules(policy) == count ? true : nil }
    }
    func editor() throws { try press("workspace.topology-nav") }
    func leave() throws { try press("workspace.project-vms") }
    func open(_ index: Int) throws {
        try press("workspace.project." + projects[index])
        try editor()
    }
    func save() throws {
        try press("topology.save")
        try answer("topology.save.confirm")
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
        try visible("topology.node.net:dmz", "10.80.1.0/24")
        try visible("topology.node.vm:web", "10.80.1.10")
        try visible("topology.node.route:dmz-to-lan", "via router")
        try leave()
        try editor()
    }
    for minimized in [true, false] {
        let flag = NSNumber(value: minimized)
        guard AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, flag) == .success else {
            throw CheckFailure("Could not minimize/restore the test window")
        }
        _ = try wait("window visibility") { (attr(win, kAXMinimizedAttribute) as? Bool) == minimized ? true : nil }
    }
    try visible("topology.node.vm:router", "10.80.1.2")

    // Access matrix: cancel a rule deletion, add a rule, keep the draft when the switch is cancelled.
    try press("Zugriff", kAXRadioButtonRole)
    try press("topology.cell.dmz.lan")
    try rules("dmz-default", 1)
    try press("topology.rule.dmz-default.0.delete")
    try answer("topology.confirm-delete.cancel")
    try rules("dmz-default", 1)
    try press("topology.cell.containers.lan")
    try rules("containers-default", 1)
    try press("topology.rule.add")
    try rules("containers-default", 2)
    try press("workspace.project." + projects[1])
    try answer("Abbrechen")
    try rules("containers-default", 2)

    // A new network and a deleted VM change the YAML; the deletion also drops its stored position.
    try press("Karte", kAXRadioButtonRole)
    try press("topology.add.net")
    try visible("topology.node.net:net", "10.110.0.0/24")
    try press("topology.node.vm:host")
    try press("topology.delete")
    try answer("topology.confirm-delete.accept")
    try gone("topology.node.vm:host")
    try press("topology.undo")
    _ = try element("topology.node.vm:host")
    try press("topology.redo")
    try gone("topology.node.vm:host")
    try press("topology.save")
    try status("VM host entfernt")
    try answer("topology.save.cancel")
    try press("workspace.project." + projects[1])
    try answer("Abbrechen")

    // Fail the real atomic renames, first for YAML, then for the sidecar only.
    func lock(_ folder: URL, check: () throws -> Void) throws {
        let permissions = try fm.attributesOfItem(atPath: folder.path)[.posixPermissions]!
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder.path) }
        try check()
    }
    try lock(folders[0]) {
        try save()
        try status("hypernetwork.config.yaml konnte nicht gespeichert werden")
        guard try Data(contentsOf: yaml) == originalYAML, try Data(contentsOf: layout) == originalLayout
        else { throw CheckFailure("Failed config PUT changed files") }
    }
    try lock(layoutDirectory) {
        try save()
        try status("YAML gespeichert. Das Layout konnte nicht gespeichert werden.")
        guard try Data(contentsOf: yaml) != originalYAML, try Data(contentsOf: layout) == originalLayout
        else { throw CheckFailure("Partial save did not match reported state") }
    }
    try save()
    try status("Gespeichert und validiert.")
    let savedYAML = try String(contentsOf: yaml, encoding: .utf8)
    let savedLayout = try Data(contentsOf: layout)
    guard savedYAML.contains("# hand-edited topology"), savedYAML.contains("onRotate: reinject # preserve CA"),
          savedYAML.contains("10.110.0.0/24"), !savedYAML.contains("10.90.0.11"),
          try nodes(savedLayout) == nodes(originalLayout).filter({ $0.key != "vm:host" }),
          try Data(contentsOf: secondYAML) == otherBefore else { throw CheckFailure("Wrong saved project") }
    try leave()
    try editor()
    try visible("topology.node.net:net", "10.110.0.0/24")
    try press("Zugriff", kAXRadioButtonRole)
    try press("topology.cell.containers.lan")
    try rules("containers-default", 2)
    try press("Karte", kAXRadioButtonRole)

    try open(1)
    try visible("topology.node.vm:web", "10.90.0.10")
    guard tree(win, { id($0) == "topology.node.net:dmz" }) == nil else { throw CheckFailure("First project is still visible") }
    try press("topology.add.net")
    try save()
    try status("CLI-Validate meldet Fehler")
    let secondSaved = try String(contentsOf: secondYAML, encoding: .utf8)
    guard secondSaved.contains("x-future-setting: unchanged # preserve me"), Data(secondSaved.utf8) != otherBefore
    else { throw CheckFailure("Unknown YAML field was lost") }
    try press("topology.add.vm")
    try press("workspace.project." + projects[0])
    try answer("Verwerfen")
    try editor()
    try visible("topology.node.net:net", "10.110.0.0/24")
    guard try Data(contentsOf: secondYAML) == Data(secondSaved.utf8) else { throw CheckFailure("Discard wrote files") }

    let secondLayout = folders[1].appendingPathComponent(".vzctl/diagram.json")
    try fm.createDirectory(at: secondLayout.deletingLastPathComponent(), withIntermediateDirectories: true)
    let damaged = Data(#"{"schemaVersion": 99}"#.utf8)
    try damaged.write(to: secondLayout)
    try open(1)
    try status(".vzctl/diagram.json ist beschädigt")
    guard try Data(contentsOf: secondLayout) == damaged else { throw CheckFailure("Damaged layout overwritten") }
    try fm.removeItem(at: secondLayout)
    try press("topology.reload")
    try visible("topology.node.vm:web", "10.90.0.10")
    print("Two scoped projects, map, access matrix, undo, deletion, discard/cancel, partial PUTs, retry, layout, validation: OK")
}

func nodes(_ diagram: Data) throws -> [String: NSDictionary] {
    guard let object = try JSONSerialization.jsonObject(with: diagram) as? [String: Any],
          let nodes = object["nodes"] as? [String: NSDictionary] else { throw CheckFailure("Unexpected diagram") }
    return nodes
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
