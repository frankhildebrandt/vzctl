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

func identifier(_ node: AXUIElement) -> String? { attr(node, kAXIdentifierAttribute) as? String }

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

    /// Map elements by accessibility identifier, with the text each label has to contain.
    var visibleElements: [(id: String, text: String)] {
        switch self {
        case .edge: [("topology.node.net:dmz", "10.80.1.0/24"), ("topology.node.vm:web", "dmz 10.80.1.10"),
                     ("topology.node.route:dmz-to-lan", "via router")]
        case .loopback: [("topology.node.net:lan", "10.90.0.0/24"), ("topology.node.vm:web", "lan 10.90.0.10")]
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

func projectFiles(_ lab: URL) throws -> [Project: Project.Files] {
    try Dictionary(uniqueKeysWithValues: Project.allCases.map { ($0, try $0.snapshot(lab)) })
}

func prepare(_ lab: URL, repo: URL) throws -> [Project: Project.Files] {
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
    let snapshots = try projectFiles(lab)
    for (project, files) in snapshots {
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
    }
    return snapshots
}

func check(_ bundle: URL, lab: URL, baseline: [Project: Project.Files]) throws {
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
    let first = try wait("private window") { (attr(app, kAXWindowsAttribute) as? [AXUIElement])?.first }
    var window = first
    func activate(_ target: AXUIElement, _ name: String, mayDismiss: Bool = false) throws {
        let result = AXUIElementPerformAction(target, kAXPressAction as CFString)
        // AppKit sometimes detaches the pressed element before replying. The caller waits for the dismissal.
        if mayDismiss, [.attributeUnsupported, .cannotComplete, .invalidUIElement].contains(result) { return }
        guard result == .success else { throw Failure("AXPress \(name) failed (\(result.rawValue))") }
    }
    func press(_ id: String) throws {
        let button = try wait(id) { find(window) { attr($0, kAXIdentifierAttribute) as? String == id } }
        try activate(button, id)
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
                guard let map = find(window, { identifier($0) == "topology.map" }),
                      let viewport = frame(map) else { return nil as Bool? }
                // Both fixtures have the VM 'web' and the LAN prefix. Reject the
                // previous project's DMZ even if it is outside the viewport.
                if project == .loopback, find(map, { identifier($0) == "topology.node.net:dmz" }) != nil { return nil }
                for (id, text) in project.visibleElements {
                    guard let element = find(map, { identifier($0) == id }),
                          labels(element).contains(where: { $0.contains(text) }),
                          frame(element).map({ viewport.intersects($0) }) == true else { return nil }
                }
                return true
            }
        }
        print(project.rawValue + ": Debug → Topologie twice; visible " + project.visibleElements.map(\.text).joined(separator: ", "))
    }
    guard try projectFiles(lab) == baseline else { throw Failure("Debug navigation changed project files") }

    func named(_ role: String, _ names: [String], in surface: AXUIElement) throws -> AXUIElement {
        try wait(names.joined(separator: " / ")) {
            find(surface) { attr($0, kAXRoleAttribute) as? String == role && !Set(labels($0)).isDisjoint(with: names) }
        }
    }
    func requestClose() throws {
        guard let button = attr(window, kAXCloseButtonAttribute), CFGetTypeID(button) == AXUIElementGetTypeID() else {
            throw Failure("Missing project window close button")
        }
        try activate(button as! AXUIElement, "close window", mayDismiss: true)
    }
    func sheet() -> AXUIElement? {
        (attr(window, "AXSheets") as? [AXUIElement])?.last ?? find(window) {
            attr($0, kAXRoleAttribute) as? String == kAXSheetRole
        }
    }
    func answerClose(_ names: [String]) throws {
        let dialog = try wait("topology close confirmation", sheet)
        try activate(named(kAXButtonRole, names, in: dialog), names[0], mayDismiss: true)
    }
    func waitForClose() throws {
        _ = try wait("project window closed") {
            if !process.isRunning { return process.terminationReason == .exit && process.terminationStatus == 0 ? true : nil }
            guard let windows = attr(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
            return windows.contains(window) ? nil : true
        }
    }

    func commandKey(_ key: CGKeyCode) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
            event?.flags = [.maskCommand]
            event?.postToPid(process.processIdentifier)
        }
    }
    func openEdgeWorkspace() throws {
        commandKey(45) // ⌘N
        window = try wait("second workspace") {
            (attr(app, kAXWindowsAttribute) as? [AXUIElement])?.first { $0 != first }
        }
        try press("workspace.project.edge-dmz")
        try press("workspace.topology-nav")
    }

    func ruleDraft() throws {
        _ = try wait("rule draft lan → dmz") {
            find(window) { identifier($0).map { $0.hasPrefix("topology.rule.") && $0.hasSuffix(".delete") } == true }
        }
        _ = try saveButton(in: window)
    }

    func addRuleDraft() throws {
        try activate(named(kAXRadioButtonRole, ["Access", "Zugriff"], in: window), "access matrix")
        try press("topology.cell.lan.dmz")
        try press("topology.rule.add")
        try ruleDraft()
    }

    /// The save button is only enabled while the window holds a draft.
    func saveButton(in surface: AXUIElement) throws -> AXUIElement {
        try wait("topology draft") {
            find(surface) { identifier($0) == "topology.save" && attr($0, kAXEnabledAttribute) as? Bool == true }
        }
    }

    func quitWithBothDrafts() throws -> AXUIElement {
        _ = try wait("workspace sheets dismissed") { sheet() == nil ? true : nil }
        func focusedWorkspace() -> Bool {
            guard let focused = attr(app, kAXFocusedWindowAttribute) else { return false }
            return CFEqual(focused, window)
        }
        if !focusedWorkspace() {
            let raised = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            guard raised == .success else { throw Failure("Could not raise the edge-dmz workspace") }
            _ = try wait("focused edge-dmz workspace") { focusedWorkspace() ? true : nil }
        }
        commandKey(12) // ⌘Q
        return try wait("Quit confirmation naming edge-dmz and loopback") {
            guard let focused = attr(app, kAXFocusedWindowAttribute),
                  CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
            let dialog = focused as! AXUIElement
            let titles = ["Topologieänderungen verwerfen und beenden?", "Discard topology changes and quit?"]
            guard find(dialog, { !Set(labels($0)).isDisjoint(with: titles) }) != nil else { return nil }
            for project in Project.allCases {
                guard find(dialog, { node in
                    labels(node).contains { $0.components(separatedBy: .newlines).contains(project.rawValue) }
                }) != nil else { return nil }
            }
            return dialog
        }
    }

    func checkLoopbackDraft() throws {
        _ = try wait("loopback draft network") {
            find(first, { identifier($0) == "topology.map" }).flatMap { map in
                find(map) { identifier($0) == "topology.node.net:net" }
            }
        }
        _ = try saveButton(in: first)
    }

    // Save and close edge-dmz while the original loopback workspace stays open.
    try openEdgeWorkspace()
    try press("topology.add.net")
    try activate(saveButton(in: window), "save topology")
    let confirm = try wait("topology save review") { find(window) { identifier($0) == "topology.save.confirm" } }
    try activate(confirm, "confirm save", mayDismiss: true)
    _ = try wait("saved network validated") {
        find(window) { node in
            labels(node).contains { $0.contains("Saved and validated.") || $0.contains("Gespeichert und validiert.") }
        }
    }
    let saved = try projectFiles(lab)
    guard let edge = saved[.edge], edge.yaml != baseline[.edge]?.yaml,
          edge.diagram == baseline[.edge]?.diagram, // a new network has no stored position
          saved[.loopback] == baseline[.loopback] else { throw Failure("Unexpected saved project files") }
    try requestClose()
    try waitForClose()
    guard try projectFiles(lab) == saved else { throw Failure("Closing the saved topology changed project files") }

    window = first
    try press("topology.add.net")
    try checkLoopbackDraft()
    try openEdgeWorkspace()
    try addRuleDraft()
    try requestClose()
    try answerClose(["Cancel", "Abbrechen"])
    _ = try wait("close confirmation dismissed") { sheet() == nil ? true : nil }
    try ruleDraft()

    let cancelDialog = try quitWithBothDrafts()
    try activate(named(kAXButtonRole, ["Abbrechen", "Cancel"], in: cancelDialog), "cancel Quit", mayDismiss: true)
    _ = try wait("both workspaces after cancelling Quit") {
        guard let windows = attr(app, kAXWindowsAttribute) as? [AXUIElement],
              !windows.contains(cancelDialog), windows.contains(first), windows.contains(window) else { return nil as Bool? }
        return true
    }
    try checkLoopbackDraft()
    try ruleDraft()
    guard try projectFiles(lab) == saved else { throw Failure("Cancelling Quit changed project files") }

    try requestClose()
    try answerClose(["Discard", "Verwerfen"])
    try waitForClose()
    try checkLoopbackDraft()
    guard try projectFiles(lab) == saved else { throw Failure("Discarding one window changed project files") }

    try openEdgeWorkspace()
    try addRuleDraft()
    let discardDialog = try quitWithBothDrafts()
    try activate(named(kAXButtonRole, ["Verwerfen und beenden", "Discard and Quit"], in: discardDialog),
                 "discard both edits and quit", mayDismiss: true)
    _ = try wait("normal exit after Discard and Quit") { process.isRunning ? nil : true }
    process.waitUntilExit()
    guard process.terminationReason == .exit, process.terminationStatus == 0,
          try projectFiles(lab) == saved else { throw Failure("Quit did not preserve the saved project files") }
    print("Quit named both dirty projects. Cancel kept both edits. Discard and Quit exited normally with YAML and layouts unchanged.")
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
        if argument == "--probe" {
            guard try projectFiles(folder) == before else { throw Failure("Project YAML or layout changed") }
            print("Verified both registered projects, debug sources, unchanged YAML and present/absent layout.")
        } else {
            try check(URL(fileURLWithPath: argument).standardizedFileURL, lab: folder, baseline: before)
        }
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
